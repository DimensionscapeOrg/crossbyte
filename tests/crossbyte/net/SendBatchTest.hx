package crossbyte.net;

import crossbyte.core.CrossByte;
import crossbyte.events.ProgressEvent;
import crossbyte.events.ServerSocketConnectEvent;
import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import utest.Assert;
import utest.Async;

/**
	A pass's writes to many TCP connections, made in one batch and shared out
	among the runtime's sending threads (`CrossByte.sendThreads`): every
	byte arrives, once and in order; a peer that stops reading holds its own
	connection, high and then drained or closed at its output limit, as it
	would one write at a time, while the rest go on; the application, told
	of one connection's write, finds every other write of the batch already
	taken in, and may write to, or close, any of them; with no threads it is
	one write after another, as before; and the native batch says what each
	write came to.
**/
@:access(crossbyte.core.CrossByte)
@:access(crossbyte._internal.socket.SendBatch)
class SendBatchTest extends utest.Test {
	#if cpp
	// Past the 32 writes a batch shares out from.
	static inline var MANY:Int = 96;

	var __saved:Int = -1;

	function setup():Void {
		__saved = CrossByte.current().sendThreads;
	}

	function teardown():Void {
		CrossByte.current().sendThreads = __saved;
	}

	/**
		96 connections, 30 passes, one to three messages each a pass of
		lengths that vary: each peer reads every message its connection sent,
		once, in order, and whole; and the sending threads made some of the
		writes.
	**/
	@:timeout(30000)
	public function testEveryByteArrivesOnceAndInOrderWithTheSendingThreads(async:Async):Void {
		var runtime = CrossByte.current();
		runtime.sendThreads = 3;
		var readers = new Readers();
		NetPump.until(() -> readers.port != 0, 5.0, function(_) {
			var connections = __dial(readers.port, MANY);
			NetPump.until(() -> __allReady(connections), 10.0, function(ready) {
				Assert.isTrue(ready, "not every connection came up");
				var before = __written(runtime);
				var sent:Array<Int> = [for (_ in 0...MANY) 0];
				var passes = 0;
				NetPump.until(() -> {
					if (passes < 30) {
						for (id in 0...MANY) {
							for (_ in 0...1 + (id + passes) % 3) {
								connections[id].send(Message.make(id, sent[id]++));
							}
						}
						passes++;
					}
					return passes == 30 && readers.totalMessages() == __sum(sent);
				}, 20.0, function(done) {
					Assert.isTrue(done, 'the peers read ${readers.totalMessages()} of ${__sum(sent)} messages');
					Assert.equals(0, readers.faults.length, "a peer read something wrong: " + readers.faults.slice(0, 5));
					for (id in 0...MANY) {
						Assert.equals(sent[id], readers.messages(id), 'connection $id');
					}
					var after = __written(runtime);
					Assert.isTrue(after.written - before.written >= MANY * 30, 'only ${after.written - before.written} writes were batched');
					Assert.isTrue(after.byThreads > before.byThreads, "the sending threads made none of the writes");
					__close(connections);
					readers.close();
					async.done();
				});
			});
		});
	}

	/**
		40 connections in each batch: five to a peer that never reads, with
		an output limit, which close as `Reason.Overflow`; five to a peer that
		stops reading, which go past their high water and are drained once it
		reads again; and thirty to peers that read, which read everything,
		once and in order, throughout.
	**/
	@:timeout(40000)
	public function testAPeerThatStopsReadingHoldsOnlyItsOwnConnection(async:Async):Void {
		var runtime = CrossByte.current();
		runtime.sendThreads = 3;
		var never = new Stalled();
		var paused = new Stalled();
		var readers = new Readers();
		NetPump.until(() -> never.port != 0 && paused.port != 0 && readers.port != 0, 5.0, function(_) {
			var connections:Array<NetConnection> = [];
			var reasons:Array<Array<Reason>> = [];
			var highs:Array<Int> = [for (_ in 0...40) 0];
			var drains:Array<Int> = [for (_ in 0...40) 0];
			for (id in 0...40) {
				var port = id < 5 ? never.port : id < 10 ? paused.port : readers.port;
				var ended:Array<Reason> = [];
				reasons.push(ended);
				var connection = new NetConnection('tcp://127.0.0.1:$port', null, null, reason -> ended.push(reason));
				var socket = NetConnection.toSocket(connection);
				if (Socket.bufferSizeSupported) {
					socket.sendBufferSize = 16 * 1024;
				}
				if (id < 5) {
					socket.maxOutputBufferSize = 256 * 1024;
				}
				connection.outputHighWater = 128 * 1024;
				connection.outputLowWater = 0;
				connection.onOutputHigh = () -> highs[id]++;
				connection.onOutputDrained = () -> drains[id]++;
				connections.push(connection);
			}
			NetPump.until(() -> __allReady(connections) && never.accepted == 5 && paused.accepted == 5, 10.0, function(ready) {
				Assert.isTrue(ready, "not every connection came up");
				var sent:Array<Int> = [for (_ in 0...40) 0];
				var piece = 16 * 1024 - Message.HEADER;
				var passes = 0;
				var held = () -> {
					for (id in 0...10) {
						if (id < 5 ? reasons[id].length == 0 : highs[id] == 0) {
							return false;
						}
					}
					return true;
				};
				NetPump.until(() -> {
					if (!held() && passes < 2000) {
						for (id in 0...40) {
							if (connections[id].connected && (id >= 10 || highs[id] == 0 || id < 5)) {
								connections[id].send(Message.make(id, sent[id]++, piece));
							}
						}
						passes++;
					}
					return held();
				}, 20.0, function(done) {
					Assert.isTrue(done, 'not every stalled connection was held after $passes passes: highs ${highs.slice(0, 10)}, ended ${[for (r in reasons.slice(0, 5)) r.length]}');
					for (id in 0...5) {
						Assert.isTrue(reasons[id].length > 0 && reasons[id][0].match(Overflow), 'connection $id to a peer that never reads ended with ${reasons[id]}');
					}
					for (id in 5...10) {
						Assert.equals(1, highs[id], 'connection $id to a peer that stopped reading');
						Assert.equals(0, drains[id]);
						Assert.isTrue(connections[id].bytesPending > 0, 'connection $id has nothing waiting');
						Assert.equals(0, reasons[id].length);
					}
					paused.readAll();
					NetPump.until(() -> {
						for (id in 5...10) {
							if (drains[id] == 0) {
								return false;
							}
						}
						return readers.totalMessages() == __sum(sent.slice(10)) && paused.messages() == __sum(sent.slice(5, 10));
					}, 20.0, function(drained) {
						Assert.isTrue(drained, 'drains ${drains.slice(5, 10)}, readers ${readers.totalMessages()} of ${__sum(sent.slice(10))}, paused ${paused.messages()} of ${__sum(sent.slice(5, 10))}');
						for (id in 5...10) {
							Assert.equals(1, drains[id], 'connection $id was not told it drained');
							Assert.equals(0, connections[id].bytesPending);
							Assert.equals(sent[id], paused.readers.messages(id), 'connection $id');
						}
						for (id in 10...40) {
							Assert.equals(sent[id], readers.messages(id), 'connection $id');
							Assert.equals(0, reasons[id].length, 'connection $id to a reading peer ended');
						}
						Assert.equals(0, readers.faults.length, "a peer read something wrong: " + readers.faults.slice(0, 5));
						Assert.equals(0, paused.readers.faults.length, "a paused peer read something wrong: " + paused.readers.faults.slice(0, 5));
						__close(connections);
						never.close();
						paused.close();
						readers.close();
						async.done();
					});
				});
			});
		});
	}

	/**
		Told its connection is past its high water, as the batch it was in
		is told, the application finds every other connection's write of the
		batch already taken in (nothing waiting), writes again to each, and
		closes one: each peer reads every message once, in order, and the one
		closed reads what was written before and then its end.

		The connection told goes to a peer that reads nothing. Every pass
		writes a megabyte to it and a message to each of the others, so the
		pass whose write the system first refuses, or cuts short, is a batch
		with the others in it: Windows takes megabytes into a loopback send
		buffer of 16 KB before it refuses one, Linux what fits.
	**/
	@:timeout(30000)
	public function testOneToldOfItsWriteFindsTheBatchTakenInAndMayWriteOrClose(async:Async):Void {
		var runtime = CrossByte.current();
		runtime.sendThreads = 3;
		var stalled = new Stalled();
		var readers = new Readers();
		NetPump.until(() -> stalled.port != 0 && readers.port != 0, 5.0, function(_) {
			var connections:Array<NetConnection> = [];
			for (id in 0...41) {
				connections.push(new NetConnection('tcp://127.0.0.1:${id == 0 ? stalled.port : readers.port}'));
			}
			var first = NetConnection.toSocket(connections[0]);
			if (Socket.bufferSizeSupported) {
				first.sendBufferSize = 16 * 1024;
			}
			var sent:Array<Int> = [for (_ in 0...41) 0];
			var told = 0;
			var waitingWhenTold:Array<Int> = [];
			var batchesBefore:Float = 0;
			var batchesWhenTold:Float = 0;
			connections[0].outputHighWater = 64 * 1024;
			connections[0].onOutputHigh = () -> {
				told++;
				batchesWhenTold = __written(runtime).written;
				for (id in 1...41) {
					waitingWhenTold.push(connections[id].bytesPending);
				}
				for (id in 2...41) {
					connections[id].send(Message.make(id, sent[id]++));
				}
				connections[1].close();
			};
			NetPump.until(() -> __allReady(connections) && stalled.accepted == 1, 10.0, function(ready) {
				Assert.isTrue(ready, "not every connection came up");
				var passes = 0;
				NetPump.until(() -> {
					if (told == 0 && passes < 400) {
						batchesBefore = __written(runtime).written;
						connections[0].send(Message.make(0, sent[0]++, 1024 * 1024));
						for (id in 1...41) {
							connections[id].send(Message.make(id, sent[id]++));
						}
						passes++;
					}
					return told > 0 && readers.totalMessages() == __sum(sent.slice(1)) && readers.ended(1);
				}, 20.0, function(done) {
					Assert.isTrue(done, 'told $told after $passes passes, the peers read ${readers.totalMessages()} of ${__sum(sent.slice(1))}, the closed one ended: ${readers.ended(1)}');
					Assert.equals(1, told);
					Assert.isTrue(batchesWhenTold - batchesBefore >= 41, 'the connection was not told from a batch of the 41 writes of its pass');
					for (i in 0...waitingWhenTold.length) {
						Assert.equals(0, waitingWhenTold[i], 'connection ${i + 1} still had its write waiting when another of its batch was told');
					}
					Assert.equals(sent[1], readers.messages(1), "the connection closed after its writes");
					for (id in 2...41) {
						Assert.equals(sent[id], readers.messages(id), 'connection $id');
					}
					Assert.equals(0, readers.faults.length, "a peer read something wrong: " + readers.faults.slice(0, 5));
					__close(connections);
					stalled.close();
					readers.close();
					async.done();
				});
			});
		});
	}

	/** With no sending threads each connection's pass is flushed alone, as before: no batch is made. **/
	@:timeout(20000)
	public function testWithNoSendingThreadsNothingIsBatched(async:Async):Void {
		var runtime = CrossByte.current();
		runtime.sendThreads = 0;
		var readers = new Readers();
		NetPump.until(() -> readers.port != 0, 5.0, function(_) {
			var connections = __dial(readers.port, 40);
			NetPump.until(() -> __allReady(connections), 10.0, function(ready) {
				Assert.isTrue(ready, "not every connection came up");
				var before = __written(runtime);
				for (round in 0...3) {
					for (id in 0...40) {
						connections[id].send(Message.make(id, round));
					}
				}
				NetPump.until(() -> readers.totalMessages() == 120, 10.0, function(done) {
					Assert.isTrue(done, 'the peers read ${readers.totalMessages()} of 120');
					Assert.equals(0, readers.faults.length);
					var after = __written(runtime);
					Assert.equals(before.written, after.written, "writes were batched with no sending threads");
					Assert.equals(0, runtime.__passSends.length);
					__close(connections);
					readers.close();
					async.done();
				});
			});
		});
	}

	/**
		The native batch itself, from the sending threads: each write's
		outcome is the bytes taken, a socket closed beforehand is a failed
		write that stops nothing else, a peer that reads nothing takes part
		of a large write and then nothing, and a span outside its storage is
		refused before anything is written.
	**/
	public function testTheNativeBatchSaysWhatEachWriteCameTo():Void {
		var listener = new sys.net.Socket();
		listener.bind(new sys.net.Host("127.0.0.1"), 0);
		listener.listen(64);
		var port = listener.host().port;
		var clients:Array<sys.net.Socket> = [];
		var peers:Array<sys.net.Socket> = [];
		for (_ in 0...40) {
			var client = new sys.net.Socket();
			client.connect(new sys.net.Host("127.0.0.1"), port);
			client.setBlocking(false);
			clients.push(client);
			peers.push(listener.accept());
		}
		// The last client's peer reads nothing, with small buffers both ways;
		// entry 38 is a socket closed beforehand.
		@:privateAccess clients[39].__askBufferSize(false, 16 * 1024);
		@:privateAccess peers[39].__askBufferSize(true, 16 * 1024);

		var handles:Array<Dynamic> = [];
		var datas:Array<Dynamic> = [];
		var spans:Array<Int> = [];
		for (i in 0...40) {
			var length = i == 39 ? 8 * 1024 * 1024 : 100 + i;
			var data = haxe.io.Bytes.alloc(length + 7);
			for (k in 0...data.length) {
				data.set(k, (i * 7 + k) & 0xFF);
			}
			handles.push(i == 38 ? __closedHandle() : @:privateAccess clients[i].__s);
			datas.push(data.getData());
			spans.push(7);
			spans.push(length);
			spans.push(0);
		}
		crossbyte._internal.net.NativeSocketAddress.sendStreams(handles, datas, spans, 40, 3);

		for (i in 0...38) {
			Assert.equals(100 + i, spans[3 * i + 2], 'write $i');
			var got = haxe.io.Bytes.alloc(100 + i);
			peers[i].setTimeout(5);
			var read = 0;
			while (read < got.length) {
				read += peers[i].input.readBytes(got, read, got.length - read);
			}
			var right = true;
			for (k in 0...got.length) {
				if (got.get(k) != ((i * 7 + 7 + k) & 0xFF)) {
					right = false;
				}
			}
			Assert.isTrue(right, 'peer $i read the wrong bytes');
		}
		Assert.equals(crossbyte._internal.socket.SendBatch.FAILED, spans[3 * 38 + 2], "a closed socket's write");
		// Windows takes a first write into an empty send buffer whole, however
		// large; Linux takes what fits.
		var took = spans[3 * 39 + 2];
		Assert.isTrue(took > 0 && took <= 8 * 1024 * 1024, 'a peer that reads nothing took $took of a large write');

		// Asked again, it takes what room is left, and then none.
		var outcome = 0;
		for (_ in 0...100) {
			var again = [7, 64 * 1024, 0];
			crossbyte._internal.net.NativeSocketAddress.sendStreams([handles[39]], [datas[39]], again, 1, 0);
			outcome = again[2];
			if (outcome == crossbyte._internal.socket.SendBatch.REFUSED) {
				break;
			}
		}
		Assert.equals(crossbyte._internal.socket.SendBatch.REFUSED, outcome, "a full socket's write");

		// A span past its storage, before anything is written.
		Assert.raises(() -> crossbyte._internal.net.NativeSocketAddress.sendStreams([handles[0]], [datas[0]], [100, 1000, 0], 1, 0));

		for (s in clients) {
			try s.close() catch (_:Dynamic) {}
		}
		for (s in peers) {
			try s.close() catch (_:Dynamic) {}
		}
		listener.close();
	}

	/** A native handle whose socket has been closed. **/
	static function __closedHandle():Dynamic {
		var socket = new sys.net.Socket();
		var handle:Dynamic = @:privateAccess socket.__s;
		socket.close();
		return handle;
	}

	static function __dial(port:Int, count:Int):Array<NetConnection> {
		return [for (_ in 0...count) new NetConnection('tcp://127.0.0.1:$port')];
	}

	static function __allReady(connections:Array<NetConnection>):Bool {
		for (connection in connections) {
			if (!connection.connected) {
				return false;
			}
		}
		return true;
	}

	static function __close(connections:Array<NetConnection>):Void {
		for (connection in connections) {
			connection.close();
		}
	}

	static function __sum(values:Array<Int>):Int {
		var total = 0;
		for (v in values) {
			total += v;
		}
		return total;
	}

	static function __written(runtime:CrossByte):{written:Float, byThreads:Float} {
		var batch = runtime.__sendBatch;
		return batch == null ? {written: 0, byThreads: 0} : {written: batch.written, byThreads: batch.writtenByThreads};
	}
	#end
}

#if cpp
/**
	A message that says where it is from: connection, sequence number and
	length, then that many bytes worked out from the three, so a peer can tell
	a byte lost, repeated or out of place.
**/
private class Message {
	public static inline var HEADER:Int = 12;

	public static function make(id:Int, seq:Int, ?length:Int):ByteArray {
		if (length == null) {
			length = 1 + (id * 31 + seq * 17) % 700;
		}
		var message = new ByteArray();
		message.writeInt(id);
		message.writeInt(seq);
		message.writeInt(length);
		for (k in 0...length) {
			message.writeByte(byte(id, seq, k));
		}
		message.position = 0;
		return message;
	}

	public static inline function byte(id:Int, seq:Int, k:Int):Int {
		return (id * 13 + seq * 7 + k) & 0xFF;
	}
}

/** Reads the streams of many connections, message by message, and keeps count, and what was wrong. **/
private class Streams {
	public var faults:Array<String> = [];

	var __counts:Map<Int, Int> = new Map();
	var __ended:Map<Int, Bool> = new Map();

	public function new() {}

	public function messages(id:Int):Int {
		return __counts.exists(id) ? __counts.get(id) : 0;
	}

	public function ended(id:Int):Bool {
		return __ended.exists(id);
	}

	public function total():Int {
		var all = 0;
		for (n in __counts) {
			all += n;
		}
		return all;
	}

	/** A stream's buffer, read from; `id` once its first message has said it. **/
	public function read(buffer:ByteArray, stream:{id:Int}):Void {
		while (buffer.length - buffer.position >= Message.HEADER) {
			var start = buffer.position;
			var id = buffer.readInt();
			var seq = buffer.readInt();
			var length = buffer.readInt();
			if (buffer.length - buffer.position < length) {
				buffer.position = start;
				break;
			}
			if (stream.id < 0) {
				stream.id = id;
			}
			var expected = messages(id);
			if (id != stream.id) {
				faults.push('stream of $id carried $id');
			} else if (seq != expected) {
				faults.push('connection $id: message $seq where $expected was due');
			}
			for (k in 0...length) {
				if (buffer.readUnsignedByte() != Message.byte(id, seq, k)) {
					faults.push('connection $id: message $seq is wrong at $k');
					break;
				}
			}
			buffer.position = start + Message.HEADER + length;
			__counts.set(id, expected + 1);
		}
		if (buffer.position == buffer.length) {
			buffer.clear();
		}
	}

	public function end(stream:{id:Int}):Void {
		if (stream.id >= 0) {
			__ended.set(stream.id, true);
		}
	}
}

/** A server whose every connection is read as it arrives. **/
private class Readers {
	public var port(get, never):Int;
	public var faults(get, never):Array<String>;

	var __server:ServerSocket;
	var __streams:Streams = new Streams();
	var __sockets:Array<Socket> = [];

	public function new() {
		__server = new ServerSocket();
		__server.addEventListener(ServerSocketConnectEvent.CONNECT, function(e:ServerSocketConnectEvent) {
			var socket:Socket = e.socket;
			__sockets.push(socket);
			var buffer = new ByteArray();
			var stream = {id: -1};
			socket.addEventListener(ProgressEvent.SOCKET_DATA, function(_) {
				socket.readBytes(buffer, buffer.length, socket.bytesAvailable);
				__streams.read(buffer, stream);
			});
			socket.addEventListener(crossbyte.events.Event.CLOSE, _ -> __streams.end(stream));
		});
		__server.bind(0, "127.0.0.1");
		__server.listen(256);
	}

	public function messages(id:Int):Int {
		return __streams.messages(id);
	}

	public function ended(id:Int):Bool {
		return __streams.ended(id);
	}

	public function totalMessages():Int {
		return __streams.total();
	}

	public function close():Void {
		for (socket in __sockets) {
			try socket.close() catch (_:Dynamic) {}
		}
		__server.close();
	}

	function get_port():Int {
		return __server.localPort;
	}

	function get_faults():Array<String> {
		return __streams.faults;
	}
}

/**
	A server that reads nothing, with small buffers, holding at most a
	kilobyte unread, until told to read; then it reads every connection as
	`Readers` does.
**/
private class Stalled {
	public var port(get, never):Int;
	public var accepted(default, null):Int = 0;
	public var readers(default, null):Streams = new Streams();

	var __server:ServerSocket;
	var __reading:Bool = false;
	var __connections:Array<{socket:Socket, buffer:ByteArray, stream:{id:Int}}> = [];

	public function new() {
		__server = new ServerSocket();
		if (Socket.bufferSizeSupported) {
			__server.receiveBufferSize = 16 * 1024;
		}
		__server.addEventListener(ServerSocketConnectEvent.CONNECT, function(e:ServerSocketConnectEvent) {
			var socket:Socket = e.socket;
			accepted++;
			socket.maxInputBufferSize = 1024;
			var connection = {socket: socket, buffer: new ByteArray(), stream: {id: -1}};
			__connections.push(connection);
			socket.addEventListener(ProgressEvent.SOCKET_DATA, function(_) {
				if (__reading) {
					__drain(connection);
				}
			});
		});
		__server.bind(0, "127.0.0.1");
		__server.listen(64);
	}

	public function readAll():Void {
		__reading = true;
		for (connection in __connections) {
			connection.socket.maxInputBufferSize = 0;
			__drain(connection);
		}
	}

	public function messages():Int {
		return readers.total();
	}

	public function close():Void {
		for (connection in __connections) {
			try connection.socket.close() catch (_:Dynamic) {}
		}
		__server.close();
	}

	function __drain(connection:{socket:Socket, buffer:ByteArray, stream:{id:Int}}):Void {
		if (connection.socket.bytesAvailable > 0) {
			connection.socket.readBytes(connection.buffer, connection.buffer.length, connection.socket.bytesAvailable);
			readers.read(connection.buffer, connection.stream);
		}
	}

	function get_port():Int {
		return __server.localPort;
	}
}
#end
