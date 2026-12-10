package crossbyte._internal.http.h3;

// Not built for the browser, which speaks HTTP/3 itself.
#if !(js && !nodejs)
import crossbyte.core.CrossByte;
import crossbyte.http.HTTPTLSOptions;

/**
	One request on its way through an `H3ClientPool`: sent on a connection to
	its origin, held to its timeouts, and sent once more when the server
	says it never acted on it.

	On the pool's runtime, but for what is set before `start`.
**/
final class H3ClientLoad {
	public final request:H3ClientRequest;

	/** Scheme, host and port: what connections are pooled by. **/
	public final origin:String;

	public final host:String;
	public final address:String;
	public final port:Int;
	public final tls:Null<HTTPTLSOptions>;

	/** Seconds it may go with nothing arriving for it, and nothing of it going out; 0 for no limit. **/
	public var idleTimeout:Float = 0.0;

	/** Seconds the response's head may take from the request's being sent; 0 for no limit. **/
	public var headTimeout:Float = 0.0;

	/** Called once, with the request done: its stream holds the response, or `failure` says why there is none. **/
	public var onDone:Null<Void->Void> = null;

	/** The request that was last sent: `request`, or the same again. **/
	public var sent(default, null):H3ClientRequest;

	/** Why it failed; null when it did not. **/
	public var failure(default, null):Null<String> = null;

	private var __pool:Null<H3ClientPool> = null;
	private var __session:Null<H3ClientSession> = null;
	private var __runtime:Null<CrossByte> = null;
	private var __done:Bool = false;
	private var __retried:Bool = false;
	private var __timer:Int = -1;
	private var __movedAt:Float = 0.0;
	private var __heardMark:Float = -1.0;
	private var __sentMark:Float = -1.0;

	public function new(request:H3ClientRequest, origin:String, host:String, address:String, port:Int, tls:Null<HTTPTLSOptions>) {
		this.request = request;
		this.origin = origin;
		this.host = host;
		this.address = address;
		this.port = port;
		this.tls = tls;
		sent = request;
	}

	/** Sends it, on `pool`'s runtime. **/
	public function start(pool:H3ClientPool):Void {
		if (__done) {
			return;
		}
		__pool = pool;
		__runtime = CrossByte.current();
		__movedAt = haxe.Timer.stamp();
		__send(request);
		__arm();
	}

	/** Gives it up, for `reason`. **/
	public function cancel(reason:String):Void {
		if (__done) {
			return;
		}
		if (__session == null) {
			__finish(reason);
		} else {
			// Which reports it done.
			__retried = true;
			__session.cancel(sent, reason);
			__finish(reason);
		}
	}

	private function __send(again:H3ClientRequest):Void {
		sent = again;
		again.onDone = __onDone;
		try {
			__session = __pool.session(origin, host, address, port, tls);
			__session.send(again);
			__pool.flush(__session);
		} catch (error:Dynamic) {
			__finish("HTTP/3 request failed: " + Std.string(error));
		}
	}

	private function __onDone(done:H3ClientRequest):Void {
		if (done != sent || __done) {
			return;
		}
		if (done.failure != null && done.retryable && !__retried) {
			__retried = true;
			var again:H3ClientRequest = new H3ClientRequest(request.method, request.scheme, request.authority, request.path, request.fields, request.body);
			again.maxBodySize = request.maxBodySize;
			__send(again);
			return;
		}
		__finish(done.failure);
	}

	private function __finish(reason:Null<String>):Void {
		if (__done) {
			return;
		}
		__done = true;
		failure = reason;
		if (__timer >= 0) {
			@:privateAccess __runtime.__timer.clear(__timer);
			__timer = -1;
		}
		if (onDone != null) {
			onDone();
		}
	}

	// ----------------------------------------------------------- deadlines

	private function __arm():Void {
		if (__done || (idleTimeout <= 0 && headTimeout <= 0)) {
			return;
		}
		var now:Float = haxe.Timer.stamp();
		var delay:Float = -1.0;
		if (idleTimeout > 0) {
			delay = __movedAt + idleTimeout - now;
		}
		if (headTimeout > 0 && (sent.stream == null || sent.stream.status < 0)) {
			var left:Float = (sent.sentAt > 0 ? sent.sentAt : now) + headTimeout - now;
			if (delay < 0 || left < delay) {
				delay = left;
			}
		}
		if (delay < 0.001) {
			delay = 0.001;
		}
		__timer = @:privateAccess __runtime.__timer.setTimeout(delay, __onTimer);
	}

	private function __onTimer():Void {
		__timer = -1;
		if (__done) {
			return;
		}
		var now:Float = haxe.Timer.stamp();
		var stream:Null<H3ClientStream> = sent.stream;
		if (headTimeout > 0 && sent.sentAt > 0 && (stream == null || stream.status < 0) && now - sent.sentAt >= headTimeout) {
			cancel('The response head from $origin did not arrive within ${headTimeout}s of the request');
			return;
		}
		if (idleTimeout > 0) {
			if (stream != null && stream.heardAt > __movedAt) {
				__movedAt = stream.heardAt;
			}
			if (stream != null && stream.quic.sent != __sentMark) {
				// It is still going out.
				__sentMark = stream.quic.sent;
				__movedAt = now;
			}
			if (now - __movedAt >= idleTimeout) {
				cancel(stream == null ? 'Connecting to $origin timed out after ${idleTimeout}s' : 'Request to $origin timed out after ${idleTimeout}s');
				return;
			}
		}
		__arm();
	}
}
#end
