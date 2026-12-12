package crossbyte._internal.net;

#if cpp
@:buildXml('<include name="${haxelib:crossbyte}/src/crossbyte/_internal/net/NativeSocketAddressBuild.xml"/>')
@:include("./NativeSocketAddress.h")
extern class NativeSocketAddress {
	@:native("crossbyte_socket_accept") public static function accept(socket:Dynamic):Dynamic;
	@:native("crossbyte_socket_host_info") public static function hostInfo(socket:Dynamic):Array<Int>;
	@:native("crossbyte_socket_peer_info") public static function peerInfo(socket:Dynamic):Array<Int>;
	@:native("crossbyte_socket_send_to") public static function sendTo(socket:Dynamic, buffer:haxe.io.BytesData, position:Int, length:Int, address:Dynamic):Int;
	@:native("crossbyte_socket_recv_from") public static function recvFrom(socket:Dynamic, buffer:haxe.io.BytesData, position:Int, length:Int, address:Dynamic):Int;
	@:native("crossbyte_socket_connect_error") public static function connectError(socket:Dynamic):Null<String>;
	@:native("crossbyte_socket_send_batch") public static function sendBatch(socket:Dynamic, chunks:Array<Dynamic>, spans:Array<Int>, targets:Array<Dynamic>, first:Int, count:Int):Int;
	/** hxcpp's select, by poll on POSIX: no ceiling on a descriptor's number there. **/
	@:native("crossbyte_socket_select") public static function select(rs:Array<Dynamic>, ws:Array<Dynamic>, es:Array<Dynamic>, timeout:Dynamic):Array<Dynamic>;

	/**
		The transfers without an exception for "would block": -1 when the
		socket has nothing to give or no room to take; a real failure still
		throws, as the throwing forms do. `tryRecv` answers 0 at the end of
		the stream. `tryRecvFrom` answers -3 for a read that found an earlier
		datagram's ICMP error instead (a destination's port unreachable),
		which says nothing about this socket: nothing was received, and more
		may be waiting.
	**/
	/**
		Writes to many stream sockets at once, for `SendBatch`: entry i is
		`spans[3i + 1]` bytes of `datas[i]` (a BytesData) from `spans[3i]`, to
		`sockets[i]`, written as `trySend` writes, again while the socket
		takes them; what it came to is left in `spans[3i + 2]`: the bytes
		taken, -1 for none taken and no room, -2 for a failed write. With
		`threads` above 0 and enough entries, that many of the process's
		sending threads share the writes with the caller's. Answers how many
		of the writes the sending threads made.
	**/
	@:native("crossbyte_stream_send_batch") public static function sendStreams(sockets:Array<Dynamic>, datas:Array<Dynamic>, spans:Array<Int>, count:Int, threads:Int):Int;
	@:native("crossbyte_socket_try_send") public static function trySend(socket:Dynamic, buffer:haxe.io.BytesData, position:Int, length:Int):Int;
	@:native("crossbyte_socket_try_recv") public static function tryRecv(socket:Dynamic, buffer:haxe.io.BytesData, position:Int, length:Int):Int;
	@:native("crossbyte_socket_try_send_to") public static function trySendTo(socket:Dynamic, buffer:haxe.io.BytesData, position:Int, length:Int, address:Dynamic):Int;
	@:native("crossbyte_socket_try_recv_from") public static function tryRecvFrom(socket:Dynamic, buffer:haxe.io.BytesData, position:Int, length:Int, address:Dynamic):Int;
	/**
		Stops Windows reporting an earlier datagram's ICMP error as a failed
		receive on this datagram socket; nothing elsewhere, where an
		unconnected socket is told nothing of them.
	**/
	@:native("crossbyte_udp_ignore_unreachable") public static function ignoreUnreachable(socket:Dynamic):Void;

	/**
		Asks that this datagram socket's sends are never fragmented (the DF bit
		over IPv4), as path MTU discovery needs. True where the system took it.
	**/
	@:native("crossbyte_udp_dont_fragment") public static function dontFragment(socket:Dynamic):Bool;

	/**
		Datagrams received in batches, by one `recvmmsg` (Linux; see
		NativeSocketAddress.cpp). `batchSupported` says whether there are
		any here; `batchNew` maps a batch of `capacity` slots of 64 KB, or
		any here; `batchNew` maps a batch of `capacity` slots of 64 KB, or
		answers null; `batchReceive` takes in up to `max` waiting datagrams
		(how many, -1 for none waiting, -2 for a kernel without the call,
		-3 for an earlier datagram's ICMP error, as `tryRecvFrom`), and
		`batchTake`/`batchCopy` read datagram `index` of them: its
		length and source, then its bytes. `batchFree` unmaps it now.
	**/
	@:native("crossbyte_udp_batch_supported") public static function batchSupported():Bool;
	@:native("crossbyte_udp_batch_new") public static function batchNew(capacity:Int):Dynamic;
	@:native("crossbyte_udp_batch_capacity") public static function batchCapacity(batch:Dynamic):Int;
	@:native("crossbyte_udp_batch_receive") public static function batchReceive(socket:Dynamic, batch:Dynamic, max:Int):Int;
	@:native("crossbyte_udp_batch_take") public static function batchTake(batch:Dynamic, index:Int, address:Dynamic):Int;
	@:native("crossbyte_udp_batch_copy") public static function batchCopy(batch:Dynamic, index:Int, buffer:haxe.io.BytesData, position:Int):Void;
	@:native("crossbyte_udp_batch_free") public static function batchFree(batch:Dynamic):Void;
}
#end
