package crossbyte._internal.quic.tls;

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
	Whether a server's certificate chain leads to a root the client trusts:
	the system's, or the roots the client was given.

	Path validation is always the platform's, never this package's: mbedTLS
	natively (against hxcpp's own load of the system store), the JCE's
	default trust manager on the jvm. Node exposes no path validator, so
	there the chain is walked here, each link checked by Node's own
	`X509Certificate.verify` and `checkIssued`, against `tls.rootCertificates`.

	Names are not checked here; `TlsCertificateNames` checks them, the same
	way everywhere.
**/
final class TlsChainVerifier {
	/**
		Checks `chain`, the certificates in the order the server sent them,
		end entity first. `roots` are the trust anchors, DER; null for the
		system's. Returns 0, or the TLS alert the chain earns.
	**/
	public static function verify(chain:Array<Bytes>, roots:Null<Array<Bytes>>):Int {
		if (chain == null || chain.length == 0) {
			return TlsAlert.BAD_CERTIFICATE;
		}
		#if cpp
		var list:Bytes = __list(chain);
		var flags:Array<Int> = [0];
		var alert:Int;
		if (roots != null) {
			var anchors:Bytes = __list(roots);
			alert = NativeQuicTls.chainVerify(Pointer.arrayElem(list.getData(), 0), list.length, QuicCrypto.__pointer(anchors, 0, anchors.length),
				anchors.length, null, cast Pointer.arrayElem(flags, 0));
		} else {
			var system:Null<sys.ssl.Certificate> = __systemRoots();
			if (system == null) {
				return TlsAlert.UNKNOWN_CA;
			}
			// No roots of its own: a length of -1 says to use the handle.
			alert = NativeQuicTls.chainVerify(Pointer.arrayElem(list.getData(), 0), list.length, Pointer.arrayElem(list.getData(), 0), -1,
				@:privateAccess system.__x, cast Pointer.arrayElem(flags, 0));
		}
		return alert;
		#elseif nodejs
		return __nodeVerify(chain, roots);
		#elseif (java || jvm)
		return __jvmVerify(chain, roots);
		#else
		return TlsAlert.UNKNOWN_CA;
		#end
	}

	/** The certificates as TLS lists them: each a 3-byte length and its DER. **/
	@:noCompletion private static function __list(certificates:Array<Bytes>):Bytes {
		var total:Int = 0;
		for (c in certificates) {
			total += 3 + c.length;
		}
		var out:Bytes = Bytes.alloc(total);
		var at:Int = 0;
		for (c in certificates) {
			out.set(at, (c.length >>> 16) & 0xff);
			out.set(at + 1, (c.length >>> 8) & 0xff);
			out.set(at + 2, c.length & 0xff);
			out.blit(at + 3, c, 0, c.length);
			at += 3 + c.length;
		}
		return out;
	}

	#if cpp
	@:noCompletion private static var __system:Null<sys.ssl.Certificate> = null;
	@:noCompletion private static var __systemLoaded:Bool = false;
	@:noCompletion private static var __systemLock:sys.thread.Mutex = new sys.thread.Mutex();

	/** The system's roots, as hxcpp's sys.ssl loads them: once a process, since a store is hundreds of certificates. **/
	@:noCompletion private static function __systemRoots():Null<sys.ssl.Certificate> {
		__systemLock.acquire();
		if (!__systemLoaded) {
			__systemLoaded = true;
			try {
				__system = sys.ssl.Certificate.loadDefaults();
			} catch (_:Dynamic) {
				__system = null;
			}
		}
		var roots:Null<sys.ssl.Certificate> = __system;
		__systemLock.release();
		return roots;
	}
	#end

	#if nodejs
	@:noCompletion private static var __nodeRoots:Null<Array<Dynamic>> = null;

	@:noCompletion private static function __x509(crypto:Dynamic, source:Dynamic):Dynamic {
		return js.Syntax.code("new ({0}).X509Certificate({1})", crypto, source);
	}

	@:noCompletion private static function __nodeVerify(chain:Array<Bytes>, roots:Null<Array<Bytes>>):Int {
		var crypto:Dynamic = QuicCrypto.node();
		var certificates:Array<Dynamic> = [];
		var anchors:Array<Dynamic> = [];
		try {
			for (c in chain) {
				certificates.push(__x509(crypto, QuicCrypto.view(c, 0, c.length)));
			}
		} catch (_:Dynamic) {
			return TlsAlert.BAD_CERTIFICATE;
		}
		try {
			if (roots != null) {
				for (r in roots) {
					anchors.push(__x509(crypto, QuicCrypto.view(r, 0, r.length)));
				}
			} else {
				if (__nodeRoots == null) {
					__nodeRoots = [];
					var pems:Array<String> = js.Lib.require("tls").rootCertificates;
					for (pem in pems) {
						try {
							__nodeRoots.push(__x509(crypto, pem));
						} catch (_:Dynamic) {}
					}
				}
				anchors = __nodeRoots;
			}
		} catch (_:Dynamic) {
			return TlsAlert.UNKNOWN_CA;
		}

		var now:Float = Date.now().getTime();
		var leaf:Dynamic = certificates[0];
		// The end entity must allow server authentication, if it says at all.
		var usage:Null<Array<String>> = leaf.keyUsage;
		if (usage != null && usage.indexOf("1.3.6.1.5.5.7.3.1") < 0 && usage.indexOf("2.5.29.37.0") < 0) {
			return TlsAlert.UNSUPPORTED_CERTIFICATE;
		}
		var current:Dynamic = leaf;
		var used:Array<Bool> = [for (_ in certificates) false];
		used[0] = true;
		// A path no longer than the chain sent, plus its root.
		for (_ in 0...certificates.length + 1) {
			if (!__current(current, now)) {
				return TlsAlert.CERTIFICATE_EXPIRED;
			}
			// A trusted certificate ends the path, whether it is the end
			// entity itself (a self-signed certificate the client was given)
			// or a root that issued the current one.
			for (anchor in anchors) {
				if (current.fingerprint256 == anchor.fingerprint256) {
					return 0;
				}
			}
			for (anchor in anchors) {
				if (__issued(current, anchor)) {
					return __current(anchor, now) ? 0 : TlsAlert.CERTIFICATE_EXPIRED;
				}
			}
			var next:Dynamic = null;
			for (i in 1...certificates.length) {
				if (!used[i] && certificates[i].ca == true && __issued(current, certificates[i])) {
					next = certificates[i];
					used[i] = true;
					break;
				}
			}
			if (next == null) {
				return TlsAlert.UNKNOWN_CA;
			}
			current = next;
		}
		return TlsAlert.UNKNOWN_CA;
	}

	@:noCompletion private static function __issued(subject:Dynamic, issuer:Dynamic):Bool {
		try {
			return subject.checkIssued(issuer) == true && subject.verify(issuer.publicKey) == true;
		} catch (_:Dynamic) {
			return false;
		}
	}

	@:noCompletion private static function __current(certificate:Dynamic, now:Float):Bool {
		var from:Float = js.Syntax.code("Date.parse({0})", certificate.validFrom);
		var to:Float = js.Syntax.code("Date.parse({0})", certificate.validTo);
		return !Math.isNaN(from) && !Math.isNaN(to) && now >= from && now <= to;
	}
	#end

	#if (java || jvm)
	@:noCompletion private static var __defaultTrust:Null<QuicJvmX509TrustManager> = null;

	@:noCompletion private static function __trustManager(store:Null<QuicJvmKeyStore>):QuicJvmX509TrustManager {
		var factory:QuicJvmTrustManagerFactory = QuicJvmTrustManagerFactory.getInstance(QuicJvmTrustManagerFactory.getDefaultAlgorithm());
		factory.init(store);
		var managers = factory.getTrustManagers();
		for (i in 0...managers.length) {
			var manager:QuicJvmTrustManager = managers[i];
			if (Std.isOfType(manager, QuicJvmX509TrustManager)) {
				return cast manager;
			}
		}
		throw "no X.509 trust manager";
	}

	@:noCompletion private static function __jvmVerify(chain:Array<Bytes>, roots:Null<Array<Bytes>>):Int {
		var factory:QuicJvmCertificateFactory;
		var certificates:java.NativeArray<QuicJvmX509Certificate> = new java.NativeArray(chain.length);
		try {
			factory = QuicJvmCertificateFactory.getInstance("X.509");
			for (i in 0...chain.length) {
				certificates[i] = cast factory.generateCertificate(new QuicJvmByteInput(chain[i].getData()));
			}
		} catch (_:Dynamic) {
			return TlsAlert.BAD_CERTIFICATE;
		}
		var manager:QuicJvmX509TrustManager;
		try {
			if (roots != null) {
				var store:QuicJvmKeyStore = QuicJvmKeyStore.getInstance(QuicJvmKeyStore.getDefaultType());
				store.load(null, null);
				for (i in 0...roots.length) {
					store.setCertificateEntry("root" + i, factory.generateCertificate(new QuicJvmByteInput(roots[i].getData())));
				}
				manager = __trustManager(store);
			} else {
				if (__defaultTrust == null) {
					__defaultTrust = __trustManager(null);
				}
				manager = __defaultTrust;
			}
		} catch (_:Dynamic) {
			return TlsAlert.UNKNOWN_CA;
		}
		try {
			// TLS 1.3 names no key exchange for the trust manager to check the
			// key's usage against; "UNKNOWN" is what the JDK's own TLS 1.3
			// passes. Extended key usage is still checked for servers.
			manager.checkServerTrusted(certificates, "UNKNOWN");
			return 0;
		} catch (e:Dynamic) {
			return __jvmAlert(e);
		}
	}

	@:noCompletion private static function __jvmAlert(e:Dynamic):Int {
		var cause:Dynamic = e;
		var depth:Int = 0;
		while (cause != null && depth < 8) {
			if (Std.isOfType(cause, QuicJvmCertificateExpired) || Std.isOfType(cause, QuicJvmCertificateNotYetValid)) {
				return TlsAlert.CERTIFICATE_EXPIRED;
			}
			var text:String = Std.string(cause);
			if (text.indexOf("Extended key usage") >= 0 || text.indexOf("ExtendedKeyUsage") >= 0) {
				return TlsAlert.UNSUPPORTED_CERTIFICATE;
			}
			if (text.indexOf("PKIX path") >= 0 || text.indexOf("unable to find valid certification path") >= 0) {
				return TlsAlert.UNKNOWN_CA;
			}
			cause = try (cause : java.lang.Throwable).getCause() catch (_:Dynamic) null;
			depth++;
		}
		return TlsAlert.BAD_CERTIFICATE;
	}
	#end
}
