import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import crossbyte.net.INetConnection;
import crossbyte.net.Protocol;
import crossbyte.net.Reason;
import crossbyte.net.Transport;
import crossbyte.rpc.RPCCommands;
import crossbyte.rpc.RPCHandler;
import crossbyte.rpc.RPCResponse;
import crossbyte.rpc.RPCSession;

/**
	What an RPC call costs: decoding and dispatching one on the handler's
	side, a one-way call from the client's stub to the handler, and a request
	answered.

	The two sessions are joined in memory, so a send is a copy and a call on
	the other side, and what is timed is RPC and nothing under it. A socket
	adds a system call either way, which is not what these are for.
**/
class BenchRpc {
	public static function run():Void {
		Bench.section("RPC");

		var link = BenchLink.pair();
		var commands = new BenchCommands();
		var handler = new BenchHandler();
		var client = new RPCSession<BenchCommands>(link.client, commands);
		var server = new RPCSession(link.server, null, handler);

		// A one-way `move(7, 1.5, -2.5)`, the frame the stub sends, fed to the
		// handler's side directly: decode, dispatch, call.
		var frame = moveFrame();
		var serverRead = link.server.onData;
		Bench.run("dispatch a one-way call (3 args)", function():Void {
			frame.position = 0;
			serverRead(frame);
		});
		var dispatched:Bool = handler.moves > 0;

		// The same, to a handler that overrides beforeCall and afterCall and
		// does nothing in them: what the hooks themselves cost a call.
		var hookedLink = BenchLink.pair();
		var hooked = new HookedBenchHandler();
		var hookedServer = new RPCSession(hookedLink.server, null, hooked);
		var hookedRead = hookedLink.server.onData;
		Bench.run("dispatch one-way, hooks overridden", function():Void {
			frame.position = 0;
			hookedRead(frame);
		});
		var hookedDispatched:Bool = hooked.moves > 0;
		if (!dispatched || !hookedDispatched) {
			Sys.println("  (the two dispatch cases above never reached the handler: they timed a refusal)");
		}

		Bench.run("one-way call, stub to handler", function():Void {
			commands.move(7, 1.5, -2.5);
		});

		Bench.run("request and response", function():Void {
			commands.name(7);
		});

		// As a caller does: a callback for the answer. The callback is made
		// once, so what is timed is registering it and running it.
		var answered:Int = 0;
		var onAnswer = (name:String) -> answered++;
		Bench.run("request, response and then()", function():Void {
			commands.later(7).then(onAnswer);
			handler.pending.complete("player");
		});

		// The same request to a method that answers with a Future: one complete
		// already (a cached answer, the same future each time, so what is
		// timed is the dispatch and not the handler's allocation), and one
		// completed after the method has returned, on this thread.
		Bench.run("request answered with a complete future", function():Void {
			commands.ready(7);
		});

		Bench.run("request answered later, same thread", function():Void {
			commands.later(7);
			handler.pending.complete("player");
		});

		// The same request from a session that gives every call a deadline:
		// a timer armed as the call is made, and cleared by its answer. A
		// session without one arms nothing, which "request and response"
		// above measures.
		var timedLink = BenchLink.pair();
		var timedCommands = new BenchCommands();
		var timedClient = new RPCSession<BenchCommands>(timedLink.client, timedCommands);
		timedClient.requestTimeout = 5.0;
		var timedServer = new RPCSession(timedLink.server, null, new BenchHandler());
		Bench.run("request and response, with a deadline", function():Void {
			timedCommands.name(7);
		});

		// A map each way, answered with the map that arrived: read into a map,
		// written again, and read into another on the caller's side. Keys
		// "key0" up and values their number, as the gRPC comparison sends.
		for (entries in [8, 256]) {
			final scores = new Map<String, Int>();
			final labels = new Map<String, String>();
			for (i in 0...entries) {
				scores.set("key" + i, i);
				labels.set("key" + i, "value" + i);
			}
			Bench.run('request and response, Map<String, Int> of $entries', function():Void {
				commands.scores(scores);
			});
			Bench.run('request and response, Map<String, String> of $entries', function():Void {
				commands.labels(labels);
			});
			Bench.run('the keys of a map of $entries, in wire order', function():Void {
				crossbyte.rpc._internal.RPCMaps.stringKeys((cast scores : haxe.ds.StringMap<Int>));
			});
		}

		// The same calls to a handler whose every method has a call policy
		// (`@:rpcLimit`: a rate limit, and a cap on its arguments' bytes) that
		// lets each through: what checking it costs a call. Last, so the
		// cases above are timed as they always were.
		var limitedLink = BenchLink.pair();
		var limited = new LimitedBenchHandler();
		var limitedServer = new RPCSession(limitedLink.server, null, limited);
		var limitedRead = limitedLink.server.onData;
		Bench.run("dispatch one-way, call policy", function():Void {
			frame.position = 0;
			limitedRead(frame);
		});

		var policedLink = BenchLink.pair();
		var policedCommands = new BenchCommands();
		var policedClient = new RPCSession<BenchCommands>(policedLink.client, policedCommands);
		var policed = new LimitedBenchHandler();
		var policedServer = new RPCSession(policedLink.server, null, policed);
		Bench.run("one-way call, stub to handler, call policy", function():Void {
			policedCommands.move(7, 1.5, -2.5);
		});
		Bench.run("request and response, call policy", function():Void {
			policedCommands.name(7);
		});

		// And limited by the caller's address as well, through a RateLimiter
		// the sessions share: a lookup of the address's bucket each call.
		var addressedLink = BenchLink.pair();
		var addressedCommands = new BenchCommands();
		var addressedClient = new RPCSession<BenchCommands>(addressedLink.client, addressedCommands);
		var addressed = new AddressLimitedBenchHandler();
		addressed.perClient = new crossbyte.net.RateLimiter(0x7FFFFFFF, 3600.0);
		var addressedServer = new RPCSession(addressedLink.server, null, addressed);
		Bench.run("one-way call, stub to handler, policy by address", function():Void {
			addressedCommands.move(7, 1.5, -2.5);
		});

		if (handler.moves == 0 || hooked.moves == 0 || client == null || server == null || hookedServer == null || timedServer == null) {
			Sys.println("  (the handler was never called)");
		}
		if (limited.moves == 0 || policed.moves == 0 || addressed.moves == 0 || limitedServer == null || policedClient == null || policedServer == null
			|| addressedClient == null || addressedServer == null) {
			Sys.println("  (a handler with a call policy was never called: the cases above timed a refusal)");
		}
	}

	/**
		The frame `commands.move(7, 1.5, -2.5)` sends, as it sends it: its op is
		the hash of the method's signature, which a frame put together by hand
		has to get right, and two of these cases once timed a refusal for an op
		no method had.
	**/
	static function moveFrame():ByteArray {
		var link = BenchLink.pair();
		var commands = new BenchCommands();
		var session = new RPCSession<BenchCommands>(link.client, commands);
		// After the session's hello, which it sends as it is made.
		link.client.capture = new ByteArray();
		commands.move(7, 1.5, -2.5);
		var frame = link.client.capture;
		link.client.capture = null;
		if (session == null || frame.length == 0) {
			throw "the stub sent nothing";
		}
		frame.position = 0;
		return frame;
	}
}

private class BenchCommands extends RPCCommands {
	public function new() {}

	@:rpc public function move(id:Int, x:Float, y:Float):Void {}

	@:rpc public function name(id:Int):RPCResponse<String> {}

	@:rpc public function ready(id:Int):RPCResponse<String> {}

	@:rpc public function later(id:Int):RPCResponse<String> {}

	@:rpc public function scores(scores:Map<String, Int>):RPCResponse<Map<String, Int>> {}

	@:rpc public function labels(labels:Map<String, String>):RPCResponse<Map<String, String>> {}
}

private class BenchHandler extends RPCHandler {
	public var moves:Int = 0;
	public var x:Float = 0;

	public function new() {}

	@:rpc public function move(id:Int, x:Float, y:Float):Void {
		moves++;
		this.x += x - y;
	}

	@:rpc public function name(id:Int):String {
		return "player";
	}

	static final readyAnswer:crossbyte.Future<String> = crossbyte.Future.resolved("player");

	public var pending:crossbyte.Completer<String>;

	@:rpc public function ready(id:Int):crossbyte.Future<String> {
		return readyAnswer;
	}

	@:rpc public function later(id:Int):crossbyte.Future<String> {
		pending = new crossbyte.Completer<String>();
		return pending.future;
	}

	@:rpc public function scores(scores:Map<String, Int>):Map<String, Int> {
		return scores;
	}

	@:rpc public function labels(labels:Map<String, String>):Map<String, String> {
		return labels;
	}
}

private class HookedBenchHandler extends BenchHandler {
	public function new() {
		super();
	}

	override public function beforeCall(method:String, requestId:Int, payloadSize:Int):Null<crossbyte.rpc.RPCError> {
		return null;
	}

	override public function afterCall(method:String, requestId:Int, error:Null<haxe.Exception>):Void {}
}

/**
	`BenchHandler` with a call policy on every method that lets every call
	through: a rate limit no bench reaches (the runtime's clock stands still
	while a case runs, so it never refills) and a cap its arguments are
	under.
**/
@:rpcLimit(calls = 0x7FFFFFFF, seconds = 1, bytes = 1024)
private class LimitedBenchHandler extends BenchHandler {
	public function new() {
		super();
	}
}

/** The same, limited by the caller's address as well. **/
@:rpcLimit(calls = 0x7FFFFFFF, seconds = 1, bytes = 1024, byAddress = perClient)
private class AddressLimitedBenchHandler extends BenchHandler {
	public var perClient:Null<crossbyte.net.RateLimiter> = null;

	public function new() {
		super();
	}
}

/** Two connections joined in memory: what one sends, the other reads at once. **/
private class BenchLink implements INetConnection {
	public var remoteAddress(get, never):String;
	public var remotePort(get, never):Int;
	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var connected(get, never):Bool;
	public var readEnabled(get, set):Bool;
	public var onData(get, set):ByteArrayInput->Void;
	public var onClose(get, set):Reason->Void;
	public var onError(get, set):Reason->Void;
	public var onReady(get, set):Void->Void;
	public var protocol:Protocol = TCP;
	public var inTimestamp(default, null):Float = 0;
	public var outTimestamp(default, null):Float = 0;
	// Not counted: nothing reads them here.
	public var bytesSent(get, never):Float;
	public var bytesReceived(get, never):Float;
	public var messagesSent(get, never):Float;
	public var messagesReceived(get, never):Float;

	@:noCompletion private inline function get_bytesSent():Float {
		return 0.0;
	}

	@:noCompletion private inline function get_bytesReceived():Float {
		return 0.0;
	}

	@:noCompletion private inline function get_messagesSent():Float {
		return 0.0;
	}

	@:noCompletion private inline function get_messagesReceived():Float {
		return 0.0;
	}

	public var peer:BenchLink;

	/** While set, what this side sends is copied here, and goes nowhere. **/
	public var capture:Null<ByteArray> = null;

	var __readEnabled:Bool = false;
	var __onData:ByteArrayInput->Void = input -> {};
	var __onClose:Reason->Void = reason -> {};
	var __onError:Reason->Void = reason -> {};
	var __onReady:Void->Void = () -> {};

	public static function pair():{client:BenchLink, server:BenchLink} {
		var client = new BenchLink();
		var server = new BenchLink();
		client.peer = server;
		server.peer = client;
		return {client: client, server: server};
	}

	public function new() {}

	public function expose():Transport {
		return null;
	}

	public function send(data:ByteArray):Void {
		if (capture != null) {
			capture.writeBytes(data, 0, data.length);
			return;
		}
		if (peer != null && peer.__readEnabled) {
			data.position = 0;
			peer.__onData(data);
		}
	}

	public function close():Void {
		__readEnabled = false;
		__onClose(Closed);
	}

	inline function get_remoteAddress():String {
		return "127.0.0.1";
	}

	inline function get_remotePort():Int {
		return 1;
	}

	inline function get_localAddress():String {
		return "127.0.0.1";
	}

	inline function get_localPort():Int {
		return 1;
	}

	inline function get_connected():Bool {
		return true;
	}

	inline function get_readEnabled():Bool {
		return __readEnabled;
	}

	inline function set_readEnabled(value:Bool):Bool {
		return __readEnabled = value;
	}

	inline function get_onData():ByteArrayInput->Void {
		return __onData;
	}

	inline function set_onData(value:ByteArrayInput->Void):ByteArrayInput->Void {
		return __onData = value != null ? value : input -> {};
	}

	inline function get_onClose():Reason->Void {
		return __onClose;
	}

	inline function set_onClose(value:Reason->Void):Reason->Void {
		return __onClose = value != null ? value : reason -> {};
	}

	inline function get_onError():Reason->Void {
		return __onError;
	}

	inline function set_onError(value:Reason->Void):Reason->Void {
		return __onError = value != null ? value : reason -> {};
	}

	inline function get_onReady():Void->Void {
		return __onReady;
	}

	inline function set_onReady(value:Void->Void):Void->Void {
		return __onReady = value != null ? value : () -> {};
	}
}
