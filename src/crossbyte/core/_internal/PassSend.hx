package crossbyte.core._internal;

#if (cpp && !macro)
/**
	A `PassFlush` whose flush is one write to one native socket, which the
	runtime makes with the pass's other such writes, at once, from its
	sending threads (`CrossByte.sendThreads`), rather than one after another
	on its own thread. It asks with `CrossByte.__queuePassSend`.

	The runtime asks in steps, so that nothing of the application's runs
	while a socket's bytes are with the system: `__gatherPass` puts the
	write in the batch, or says it cannot; once the batch has gone,
	`__settlePass` takes in what the system took; and when every write of the
	batch has been taken in, `__passSent` does what else a flush does (the
	output limit, the watermarks), which may call the application. One that
	could not be gathered is flushed with `__flushPass` instead, after the
	batch.
**/
interface PassSend extends PassFlush {
	/** Puts what is held in `batch`, and says whether it did; it calls nobody, and changes nothing but the batch. **/
	function __gatherPass(batch:crossbyte._internal.socket.SendBatch):Bool;

	/** What the system took of the gathered write (see `SendBatch`); calls nobody. **/
	function __settlePass(took:Int):Void;

	/** The rest of the flush, once the whole batch has been taken in. **/
	function __passSent():Void;
}
#end
