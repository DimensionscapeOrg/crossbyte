package crossbyte._internal.http.h3;

// Not built for the browser, which speaks HTTP/3 itself.
#if !(js && !nodejs)
import crossbyte._internal.http.PublicKeyPins;
import crossbyte._internal.net.CertificateDer;
import crossbyte._internal.quic.QuicConnectionConfig;
import crossbyte._internal.quic.QuicEndpoint;
import crossbyte._internal.quic.tls.QuicTlsClient;
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte.http.HTTPTLSOptions;
import haxe.io.Bytes;

/**
	A client's HTTP/3 connections, one to an origin, shared by every request
	made to it: requests at once are streams on one connection, and the next
	request to a host finds it open.

	On one runtime, the one it is made on, with the UDP sockets its
	connections send from.
**/
final class H3ClientPool {
	/** A connection idle this long is not used again: its server may have let it go unheard. **/
	public static inline var REUSE_SECONDS:Float = 20.0;

	// Windows an ordinary download fits: a megabyte a stream, and four all together.
	static inline var STREAM_WINDOW:Float = 1048576.0;

	static inline var CONNECTION_WINDOW:Float = 4194304.0;

	// One for IPv4 and one for IPv6, each made when first needed.
	private var __endpoint:Null<QuicEndpoint> = null;
	private var __endpoint6:Null<QuicEndpoint> = null;

	private final __sessions:Map<String, Array<PooledSession>> = new Map();
	private var __count:Int = 0;

	/** The last connection has ended: there is none open. **/
	public var onEmpty:Null<Void->Void> = null;

	public function new() {}

	/** Whether no connection is open. **/
	public var isEmpty(get, never):Bool;

	private inline function get_isEmpty():Bool {
		return __count == 0;
	}

	/**
		The session to `origin`: the one open, or one opened to `address` and
		`port`, its server to show a certificate for `host`. A session opened
		under one set of TLS options carries only requests that ask for the
		same.
	**/
	public function session(origin:String, host:String, address:String, port:Int, tls:Null<HTTPTLSOptions>):H3ClientSession {
		var list:Null<Array<PooledSession>> = __sessions.get(origin);
		if (list == null) {
			list = [];
			__sessions.set(origin, list);
		}
		for (pooled in list) {
			if (!pooled.session.retired && HTTPTLSOptions.same(pooled.tls, tls)) {
				if (pooled.session.active > 0 || haxe.Timer.stamp() - pooled.session.idleSince < REUSE_SECONDS) {
					return pooled.session;
				}
				// Left to close as its server's does.
				pooled.session.close();
				break;
			}
		}

		var session:H3ClientSession = new H3ClientSession(__endpointFor(address).connect(address, port, __tlsFor(host, tls)));
		var pooled:PooledSession = {session: session, tls: tls};
		list.push(pooled);
		__count++;
		session.onConnected = () -> __pinned(session, tls);
		session.onClosed = () -> __closed(origin, pooled);
		return session;
	}

	/** Sends what `session` has to send now, rather than on the runtime's next turn. **/
	public function flush(session:H3ClientSession):Void {
		if (__endpoint != null) {
			__endpoint.flush(session.quic);
		}
		if (__endpoint6 != null) {
			__endpoint6.flush(session.quic);
		}
	}

	/** Ends every connection. **/
	public function close():Void {
		for (list in [for (l in __sessions) l.copy()]) {
			for (pooled in list) {
				pooled.session.close();
			}
		}
		for (endpoint in [__endpoint, __endpoint6]) {
			if (endpoint != null) {
				endpoint.close();
			}
		}
		__endpoint = null;
		__endpoint6 = null;
	}

	private function __closed(origin:String, pooled:PooledSession):Void {
		var list:Null<Array<PooledSession>> = __sessions.get(origin);
		if (list == null || !list.remove(pooled)) {
			return;
		}
		if (list.length == 0) {
			__sessions.remove(origin);
		}
		if (--__count == 0 && onEmpty != null) {
			onEmpty();
		}
	}

	private function __endpointFor(address:String):QuicEndpoint {
		var six:Bool = address.indexOf(":") >= 0;
		var endpoint:Null<QuicEndpoint> = six ? __endpoint6 : __endpoint;
		if (endpoint == null) {
			var config:QuicConnectionConfig = new QuicConnectionConfig();
			config.initialMaxData = CONNECTION_WINDOW;
			config.initialMaxStreamDataBidiLocal = STREAM_WINDOW;
			// A server has none to open.
			config.initialMaxStreamsBidi = 0.0;
			endpoint = new QuicEndpoint(config);
			if (six) {
				__endpoint6 = endpoint;
			} else {
				__endpoint = endpoint;
			}
		}
		return endpoint;
	}

	private static function __tlsFor(host:String, options:Null<HTTPTLSOptions>):QuicTlsClientConfig {
		var tls:QuicTlsClientConfig = new QuicTlsClientConfig();
		tls.serverName = host;
		tls.alpn = ["h3"];
		if (options != null) {
			tls.verifyPeer = options.verifyCert;
			if (options.certAuthority != null) {
				var roots:Array<Bytes> = CertificateDer.allOf(@:privateAccess options.certAuthority.__source);
				if (roots.length == 0) {
					throw "the certificate authority could not be read";
				}
				tls.trustedRoots = roots;
			}
		}
		return tls;
	}

	/** Why the server's key is not one `options` pin, or null when it is or none is pinned. **/
	private static function __pinned(session:H3ClientSession, options:Null<HTTPTLSOptions>):Null<String> {
		if (options == null || options.pinnedPublicKeys == null || options.pinnedPublicKeys.length == 0) {
			return null;
		}
		var chain:Array<Bytes> = (cast session.quic.tls : QuicTlsClient).peerCertificates;
		var pin:Null<String> = chain.length == 0 ? null : PublicKeyPins.pinOf(chain[0]);
		if (pin == null) {
			return "The server's certificate could not be read for its public key";
		}
		pin = PublicKeyPins.normalize(pin);
		return options.pinnedPublicKeys.indexOf(pin) >= 0 ? null : 'The server\'s public key, $pin, is not one this request pins';
	}
}

private typedef PooledSession = {
	var session:H3ClientSession;
	var tls:Null<HTTPTLSOptions>;
}
#end
