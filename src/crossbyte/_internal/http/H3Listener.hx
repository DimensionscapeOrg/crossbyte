package crossbyte._internal.http;

// Not built for the browser, for the same reason as the rest of the server.
#if !(js && !nodejs)
import crossbyte._internal.http.h3.H3ErrorCode;
import crossbyte._internal.net.CertificateDer;
import crossbyte._internal.php.PHPBridge;
import crossbyte._internal.quic.QuicConnection;
import crossbyte._internal.quic.QuicConnectionConfig;
import crossbyte._internal.quic.QuicEndpoint;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import crossbyte._internal.quic.tls.TlsSigner;
import crossbyte.errors.ArgumentError;
import crossbyte.http.HTTPRequestHandler;
import crossbyte.http.HTTPServerConfig;
import crossbyte.net.Certificate;
import crossbyte.net.Key;
import crossbyte.utils.Logger;
import haxe.io.Bytes;

/**
	The HTTP/3 half of an `HTTPServer`: its UDP port, the certificates it
	presents there, and the connections it has.

	Everything of HTTP/3 the server reaches, it reaches through this, so
	`-D crossbyte_no_http3` leaves it all out.
**/
final class H3Listener {
	/**
		Asked of a connection from `address` and `port`, its handshake done:
		takes it on, answering how to give its place back once it has
		ended; or null, for one the server will not have.
	**/
	public var claim:Null<(address:String, port:Int) -> Null<Void->Void>> = null;

	public var php:Null<PHPBridge> = null;

	private final __config:HTTPServerConfig;
	private final __onResponse:(HTTPRequestHandler, Int) -> Void;
	private final __sweepWith:({}, Null<Float->Void>) -> Void;
	private final __connections:Array<H3ConnectionHandler> = [];
	private var __tls:Null<QuicTlsServerConfig> = null;
	private var __endpoint:Null<QuicEndpoint> = null;
	private var __stopped:Bool = false;

	public function new(config:HTTPServerConfig, onResponse:(HTTPRequestHandler, Int) -> Void, sweepWith:({}, Null<Float->Void>) -> Void) {
		__config = config;
		__onResponse = onResponse;
		__sweepWith = sweepWith;
	}

	// -------------------------------------------------------- certificates

	private static function __chainOf(certificate:Certificate):Array<Bytes> {
		var chain:Array<Bytes> = CertificateDer.allOf(@:privateAccess certificate.__source);
		if (chain.length == 0) {
			throw new ArgumentError("HTTP/3 needs a certificate read from a file or PEM text.");
		}
		return chain;
	}

	public function setCertificate(certificate:Certificate, key:Key):Void {
		var chain:Array<Bytes> = __chainOf(certificate);
		var signer:TlsSigner = new TlsSigner(key);
		if (__tls == null) {
			__tls = new QuicTlsServerConfig(chain, signer);
			__tls.alpn = ["h3"];
		} else {
			__tls.certificateChain = chain;
			__tls.signer = signer;
		}
	}

	public function addSniCertificate(match:String->Bool, certificate:Certificate, key:Key):Void {
		__tls.alternatives.push({match: match, certificateChain: __chainOf(certificate), signer: new TlsSigner(key)});
	}

	public function clearSniCertificates():Void {
		__tls.alternatives = [];
	}

	// ------------------------------------------------------------ the port

	/** The UDP port, or 0 while there is none: on Node, until it is bound, which is later. **/
	public var port(get, never):Int;

	private inline function get_port():Int {
		return __endpoint == null ? 0 : __endpoint.localPort;
	}

	/** Takes connections on `port`, or with `anyPort`, should that be in use, on whichever the system gives. **/
	public function listen(port:Int, anyPort:Bool):Void {
		var endpoint:QuicEndpoint = new QuicEndpoint(new QuicConnectionConfig());
		endpoint.onConnection = __onConnection;
		__endpoint = endpoint;
		#if nodejs
		var moved:Bool = false;
		endpoint.onBindFailed = (reason) -> {
			if (anyPort && !moved) {
				moved = true;
				endpoint.rebind(__config.address);
				return;
			}
			Logger.error('HTTP Server cannot serve HTTP/3 on ${__config.address}:$port: $reason');
			close();
		};
		#end
		try {
			endpoint.listen(port, __config.address, __tls);
		} catch (error:Dynamic) {
			if (!anyPort) {
				__endpoint = null;
				throw error;
			}
			endpoint.listen(0, __config.address, __tls);
		}
		__announce();
	}

	/** Has the server's other responses say where HTTP/3 is, once that is known. **/
	private function __announce():Void {
		if (__endpoint == null || __stopped) {
			return;
		}
		#if nodejs
		if (port == 0) {
			haxe.Timer.delay(__announce, 5);
			return;
		}
		#end
		__config.__altSvc = 'h3=":$port"; ma=86400';
	}

	// ----------------------------------------------------------- connections

	private function __onConnection(quic:QuicConnection):Void {
		var release:Null<Void->Void> = __stopped ? null : claim(quic.peerAddress, quic.peerPort);
		if (release == null) {
			quic.close(H3ErrorCode.EXCESSIVE_LOAD, "");
			return;
		}
		var handler:H3ConnectionHandler = new H3ConnectionHandler(quic, __config, php, __onResponse, __sweepWith);
		__connections.push(handler);
		handler.onClosed = () -> {
			if (__connections.remove(handler)) {
				release();
			}
			if (__stopped && __connections.length == 0) {
				close();
			}
		};
	}

	/** Takes no more connections. Those there are run on, and the port goes with the last of them. **/
	public function stop():Void {
		if (__stopped) {
			return;
		}
		__stopped = true;
		__config.__altSvc = null;
		if (__endpoint != null) {
			__endpoint.accepting = false;
			if (__connections.length == 0) {
				close();
			}
		}
	}

	/** Takes no more connections, and ends each there is once its requests are answered. **/
	public function beginDrain():Void {
		for (handler in __connections.copy()) {
			handler.beginDrain();
		}
		stop();
	}

	/** Ends every connection, and the port. **/
	public function close():Void {
		__stopped = true;
		__config.__altSvc = null;
		var endpoint:Null<QuicEndpoint> = __endpoint;
		if (endpoint != null) {
			__endpoint = null;
			for (handler in __connections.copy()) {
				handler.close();
			}
			endpoint.close();
		}
	}

	public function checkDeadlines(now:Float):Void {
		for (handler in __connections.copy()) {
			handler.checkDeadline(now);
		}
	}

	/** The most any one connection holds of responses its client has not taken. **/
	public function mostHeld():Int {
		var most:Int = 0;
		for (handler in __connections) {
			var held:Int = handler.heldBytes;
			if (held > most) {
				most = held;
			}
		}
		return most;
	}

	/** What they hold all together: a `Float`, as it may pass 2^31. **/
	public function totalHeld():Float {
		var total:Float = 0.0;
		for (handler in __connections) {
			total += handler.heldBytes;
		}
		return total;
	}
}
#end
