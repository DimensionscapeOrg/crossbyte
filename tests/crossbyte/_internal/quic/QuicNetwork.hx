package crossbyte._internal.quic;

#if !(js && !nodejs)
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
import haxe.io.Bytes;

/**
	Two QUIC connections joined by a simulated network on a clock of its own:
	each datagram arrives after `delay` seconds (plus up to `jitter`, which
	reorders them), unless `lossRate` or `drop` says it is lost.

	It also stands in for the server's endpoint: it makes the server's
	connection from the client's first Initial, and when told to, answers
	that Initial with Version Negotiation or a Retry first, as an endpoint
	would.
**/
class QuicNetwork {
	public var now:Float = 0.0;
	public var delay:Float = 0.01;
	public var jitter:Float = 0.0;
	public var lossRate:Float = 0.0;

	/** Bytes a second the link to the server takes, or 0 for no limit, and the bytes that may wait for it: a datagram past that is dropped. **/
	public var bandwidth:Float = 0.0;

	public var queueLimit:Int = 1000000;

	/** The largest datagram the path carries either way; a larger one is dropped, as a router drops one with DF set. **/
	public var mtu:Int = 1500;

	public var tooLarge:Int = 0;

	// When the link will have sent all that waits for it.
	@:noCompletion private var __linkFree:Float = 0.0;

	/** Return true to drop a datagram: the direction, its index in that direction, its bytes. **/
	public var drop:Null<(toServer:Bool, index:Int, data:Bytes) -> Bool> = null;

	public var client:QuicConnection;
	public var server:Null<QuicConnection> = null;
	public var serverConfig:QuicConnectionConfig;
	public var serverTls:QuicTlsServerConfig;

	/** Versions the server's endpoint speaks; anything else gets Version Negotiation. **/
	public var serverVersions:Array<Int> = [QuicVersion.V1, QuicVersion.V2];

	/** Whether the server's endpoint asks every client to Retry first. **/
	public var retry:Bool = false;

	public var onServer:Null<QuicConnection->Void> = null;

	public var sentToServer:Int = 0;
	public var sentToClient:Int = 0;
	public var droppedCount:Int = 0;
	public var retries:Int = 0;
	public var negotiations:Int = 0;

	@:noCompletion private var __seed:Int;
	@:noCompletion private final __flight:Array<InFlight> = [];
	@:noCompletion private final __buffer:Bytes = Bytes.alloc(1500);

	public function new(clientConfig:QuicConnectionConfig, clientTls:QuicTlsClientConfig, serverConfig:QuicConnectionConfig,
			serverTls:QuicTlsServerConfig, seed:Int = 1) {
		this.serverConfig = serverConfig;
		this.serverTls = serverTls;
		__seed = seed;
		client = QuicConnection.client(clientConfig, clientTls, now);
	}

	/**
		Runs until `until` holds or `maxTime` simulated seconds pass. True when
		`until` held.
	**/
	public function run(until:Void->Bool, maxTime:Float = 60.0):Bool {
		var deadline:Float = now + maxTime;
		var spins:Int = 0;
		while (now <= deadline) {
			if (until()) {
				return true;
			}
			__flush(client, true);
			if (server != null) {
				__flush(server, false);
			}
			if (until()) {
				return true;
			}
			var next:Float = Math.POSITIVE_INFINITY;
			for (f in __flight) {
				if (f.at < next) {
					next = f.at;
				}
			}
			var ct:Float = client.timeout();
			if (ct > 0 && ct < next) {
				next = ct;
			}
			if (server != null) {
				var st:Float = server.timeout();
				if (st > 0 && st < next) {
					next = st;
				}
			}
			if (next == Math.POSITIVE_INFINITY) {
				return until();
			}
			if (next > deadline) {
				// Nothing until then.
				now = deadline;
				return until();
			}
			if (next > now) {
				now = next;
				spins = 0;
			} else if (++spins > 100000) {
				throw "the network made no progress";
			}
			// Deliver what has arrived, earliest first.
			__flight.sort((a, b) -> a.at < b.at ? -1 : a.at > b.at ? 1 : a.order - b.order);
			while (__flight.length > 0 && __flight[0].at <= now) {
				var f:InFlight = __flight.shift();
				if (f.toServer) {
					__toServer(f.data);
				} else {
					client.receive(f.data, 0, f.data.length, now);
				}
			}
			if (client.timeout() > 0 && now >= client.timeout()) {
				client.onTimeout(now);
			}
			if (server != null && server.timeout() > 0 && now >= server.timeout()) {
				server.onTimeout(now);
			}
		}
		return until();
	}

	/** Delivers `data` to the client now, as if from the server's address: a stateless reset, a forged packet. **/
	public function inject(data:Bytes, toServer:Bool):Void {
		__flight.push({at: now, toServer: toServer, data: data, order: __order++});
	}

	@:noCompletion private var __order:Int = 0;

	@:noCompletion private function __flush(c:QuicConnection, fromClient:Bool):Void {
		for (_ in 0...10000) {
			var n:Int = c.send(__buffer, now);
			if (n <= 0) {
				if (c.__notifyWritable()) {
					continue;
				}
				return;
			}
			__post(__buffer.sub(0, n), fromClient);
		}
		throw "a connection would not stop sending";
	}

	@:noCompletion private function __post(data:Bytes, toServer:Bool):Void {
		var index:Int = toServer ? sentToServer++ : sentToClient++;
		if (data.length > mtu) {
			tooLarge++;
			droppedCount++;
			return;
		}
		if ((drop != null && drop(toServer, index, data)) || (lossRate > 0 && __random() < lossRate)) {
			droppedCount++;
			return;
		}
		var leaves:Float = now;
		if (bandwidth > 0 && toServer) {
			var free:Float = __linkFree > now ? __linkFree : now;
			if ((free - now) * bandwidth + data.length > queueLimit) {
				droppedCount++;
				return;
			}
			leaves = free + data.length / bandwidth;
			__linkFree = leaves;
		}
		var at:Float = leaves + delay + (jitter > 0 ? __random() * jitter : 0.0);
		__flight.push({at: at, toServer: toServer, data: data, order: __order++});
	}

	@:noCompletion private function __toServer(data:Bytes):Void {
		if (server != null) {
			server.receive(data, 0, data.length, now);
			return;
		}
		var h:QuicPacketHeader = new QuicPacketHeader();
		if (!h.parse(data, 0, data.length, 8)) {
			return;
		}
		var dcid:Bytes = data.sub(h.dcidOffset, h.dcidLength);
		var scid:Bytes = data.sub(h.scidOffset, h.scidLength);
		if (h.type == QuicPacketType.UNSUPPORTED_VERSION || serverVersions.indexOf(h.version) < 0) {
			negotiations++;
			var out:Bytes = Bytes.alloc(256);
			var w:QuicWriter = new QuicWriter(out);
			QuicPacketHeader.writeVersionNegotiation(w, scid, 0, scid.length, dcid, 0, dcid.length, serverVersions.concat([0x1a2a3a4a]), 0x2a);
			__post(out.sub(0, w.position), false);
			return;
		}
		if (h.type != QuicPacketType.INITIAL) {
			return;
		}
		var originalDcid:Null<Bytes> = null;
		if (retry) {
			if (h.tokenLength == 0) {
				retries++;
				// The token carries the original DCID, as a real endpoint's
				// does under a MAC; this network trusts itself.
				var newCid:Bytes = Bytes.ofHex("5e7e5e7e5e7e5e7e");
				var token:Bytes = Bytes.ofString("retry:" + dcid.toHex());
				var out:Bytes = Bytes.alloc(256);
				var w:QuicWriter = new QuicWriter(out);
				QuicRetry.write(w, h.version, scid, 0, scid.length, newCid, 0, newCid.length, token, 0, token.length, dcid, 0, dcid.length, 0x5);
				__post(out.sub(0, w.position), false);
				return;
			}
			var token:String = data.getString(h.tokenOffset, h.tokenLength);
			originalDcid = Bytes.ofHex(token.substr("retry:".length));
		}
		server = QuicConnection.server(serverConfig, serverTls, h.version, dcid, scid, originalDcid, now);
		if (onServer != null) {
			onServer(server);
		}
		server.receive(data, 0, data.length, now);
	}

	@:noCompletion private function __random():Float {
		__seed = (__seed * 1103515245 + 12345) & 0x7fffffff;
		return ((__seed >>> 8) & 0xffff) / 65536.0;
	}
}

private typedef InFlight = {
	var at:Float;
	var toServer:Bool;
	var data:Bytes;
	var order:Int;
}
#end
