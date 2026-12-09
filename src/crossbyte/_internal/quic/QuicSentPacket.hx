package crossbyte._internal.quic;

/**
	A packet sent and not yet acknowledged or declared lost (RFC 9002 §A.1.1),
	with what it carried: on acknowledgement each frame is settled, on loss
	each is queued to go again (or, for the frames that carry a current
	value, to be sent afresh).
**/
final class QuicSentPacket {
	public var packetNumber:Float;
	public var timeSent:Float;
	public var size:Int;
	public var ackEliciting:Bool;
	public var inFlight:Bool;

	/** The largest packet number an ACK in this packet acknowledged, or -1: once this is acknowledged, those need not be again. **/
	public var largestAcknowledged:Float = -1.0;

	public final frames:Array<QuicSentFrame> = [];

	public function new(packetNumber:Float, timeSent:Float) {
		this.packetNumber = packetNumber;
		this.timeSent = timeSent;
		size = 0;
		ackEliciting = false;
		inFlight = false;
	}
}

