package crossbyte._internal.quic;

/**
	Records of sent packets, kept for reuse: a connection moving data makes
	and settles one for every packet. An endpoint's connections share one, so
	a quiet connection holds none.
**/
final class QuicPacketPool {
	/** Records kept; more are left to the collector. It takes a burst of acknowledgements settling many at once to fill. **/
	static inline var MOST:Int = 1024;

	@:noCompletion private final __free:Array<QuicSentPacket> = [];

	public function new() {}

	public function take(packetNumber:Float, timeSent:Float):QuicSentPacket {
		var packet:Null<QuicSentPacket> = __free.pop();
		if (packet == null) {
			packet = new QuicSentPacket();
		}
		packet.reset(packetNumber, timeSent);
		return packet;
	}

	public inline function give(packet:QuicSentPacket):Void {
		if (__free.length < MOST) {
			__free.push(packet);
		}
	}
}
