package crossbyte._internal.quic;

/**
	The packets sent in one packet number space and not yet settled, by
	packet number: a ring, since numbers are given out in order, with a hole
	where one has been settled. An acknowledgement reaches each packet it
	names directly, however many are in flight around it.
**/
final class QuicSentLog {
	@:noCompletion private var __ring:Array<Null<QuicSentPacket>> = [];
	@:noCompletion private var __head:Int = 0;

	/** The packet number of slot 0. **/
	public var first(default, null):Float = 0.0;

	/** The slots in use, the holes among them too. **/
	public var count(default, null):Int = 0;

	public function new() {}

	/** Adds `packet`, whose number follows the last one's. **/
	public function push(packet:QuicSentPacket):Void {
		if (count == 0) {
			first = packet.packetNumber;
		} else if (packet.packetNumber != first + count) {
			throw "a packet number out of turn";
		}
		if (count == __ring.length) {
			__grow();
		}
		__ring[(__head + count) & (__ring.length - 1)] = packet;
		count++;
	}

	/** Leaves a hole for `packetNumber`, the next, which is never sent. **/
	public function skip(packetNumber:Float):Void {
		if (count == 0) {
			// Nothing before it: the next push starts past it.
			return;
		}
		if (packetNumber != first + count) {
			throw "a packet number out of turn";
		}
		if (count == __ring.length) {
			__grow();
		}
		__ring[(__head + count) & (__ring.length - 1)] = null;
		count++;
	}

	/** The packet in slot `i`, null in a hole. **/
	public inline function at(i:Int):Null<QuicSentPacket> {
		return __ring[(__head + i) & (__ring.length - 1)];
	}

	/** Takes the packet out of slot `i`, leaving a hole: `trim` when done. **/
	public function take(i:Int):Null<QuicSentPacket> {
		var at:Int = (__head + i) & (__ring.length - 1);
		var packet:Null<QuicSentPacket> = __ring[at];
		__ring[at] = null;
		return packet;
	}

	/** Drops the holes at the front. **/
	public function trim():Void {
		var mask:Int = __ring.length - 1;
		while (count > 0 && __ring[__head] == null) {
			__head = (__head + 1) & mask;
			first++;
			count--;
		}
	}

	/** Drops everything, and the ring's storage. **/
	public function clear():Void {
		__ring = [];
		__head = 0;
		count = 0;
	}

	@:noCompletion private function __grow():Void {
		var old:Array<Null<QuicSentPacket>> = __ring;
		var size:Int = old.length == 0 ? 8 : old.length * 2;
		var ring:Array<Null<QuicSentPacket>> = [];
		ring.resize(size);
		for (i in 0...count) {
			ring[i] = old[(__head + i) & (old.length - 1)];
		}
		__ring = ring;
		__head = 0;
	}
}
