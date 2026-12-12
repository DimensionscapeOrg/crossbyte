package crossbyte._internal.socket;

#if (cpp && !macro)
import crossbyte.core._internal.PassSend;

/**
	A pass's writes to native stream sockets, made in one call: by the
	runtime's thread alone, or shared with up to `CrossByte.sendThreads` of
	the process's sending threads (see NativeSocketAddress.cpp).

	A send costs a game server's thread 10 to 14 us on Windows for the few
	hundred bytes a round gives a player, nearly all of it in the system, and
	one a player a round is most of what such a server's thread does once its
	players are far apart. Sends to different sockets do not wait on one
	another in the system, so they are shared out; the runtime's thread waits
	for them, which with three threads helping is a quarter of the time.

	Everything else stays on the runtime's thread: what a write leaves
	waiting, the output limit, the events. The runtime gathers each socket's
	write (`PassSend.__gatherPass`), sends them, has each take in what the
	system took (`__settlePass`), and only then tells each (`__passSent`),
	which may run the application's code: nothing of it runs while the
	system has a socket's bytes, so nothing can write to, flush or close a
	socket whose bytes are going.

	One per runtime, made when it first sends this way.
**/
@:allow(crossbyte.core.CrossByte)
final class SendBatch {
	/** A write the system took nothing of, for want of room. **/
	public static inline var REFUSED:Int = -1;

	/** A write that failed; what `flush` would have thrown for. **/
	public static inline var FAILED:Int = -2;

	/** How many writes are gathered. **/
	public var count(default, null):Int = 0;

	/** How many writes this runtime's batches have made, all told, and how many of them the sending threads made. **/
	public var written(default, null):Float = 0;
	public var writtenByThreads(default, null):Float = 0;

	// Entry i: who gathered it, the socket's native handle and the storage
	// its bytes are in, and position, length and outcome at 3i to 3i + 2.
	var __items:Array<PassSend> = [];
	var __sockets:Array<Dynamic> = [];
	var __datas:Array<Dynamic> = [];
	var __spans:Array<Int> = [];

	public function new() {}

	/** One socket's write: `length` bytes of `data` from `position`, to the native socket `handle`. **/
	public function add(item:PassSend, handle:Dynamic, data:haxe.io.BytesData, position:Int, length:Int):Void {
		var i:Int = count++;
		__items[i] = item;
		__sockets[i] = handle;
		__datas[i] = data;
		__spans[3 * i] = position;
		__spans[3 * i + 1] = length;
		__spans[3 * i + 2] = FAILED;
	}

	/** Sends what is gathered, with up to `threads` sending threads; calls nobody. **/
	function __send(threads:Int):Void {
		if (count > 0) {
			writtenByThreads += crossbyte._internal.net.NativeSocketAddress.sendStreams(__sockets, __datas, __spans, count, threads);
			written += count;
		}
	}

	/** Who gathered entry `i`. **/
	inline function __item(i:Int):PassSend {
		return __items[i];
	}

	/** What entry `i`'s write came to: the bytes the system took, `REFUSED` or `FAILED`. **/
	inline function __outcome(i:Int):Int {
		return __spans[3 * i + 2];
	}

	/** Lets go of what was gathered, so a closed connection is not kept from the collector until the next batch. **/
	function __clear():Void {
		for (i in 0...count) {
			__items[i] = null;
			__sockets[i] = null;
			__datas[i] = null;
		}
		count = 0;
	}
}
#end
