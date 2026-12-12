package crossbyte._internal.quic;

/**
	A packet sent and not yet acknowledged or declared lost (RFC 9002 §A.1.1),
	with what it carried: on acknowledgement each frame is settled, on loss
	each is queued to go again (or, for the frames that carry a current
	value, to be sent afresh).

	Reused once settled, through a `QuicPacketPool`.
**/
final class QuicSentPacket {
	public var packetNumber:Float = 0.0;
	public var timeSent:Float = 0.0;
	public var size:Int = 0;
	public var ackEliciting:Bool = false;
	public var inFlight:Bool = false;

	/** Whether this was a probe of the path's MTU, whose loss says nothing of congestion (RFC 9000 §14.4). **/
	public var mtuProbe:Bool = false;

	/** The largest packet number an ACK in this packet acknowledged, or -1: once this is acknowledged, those need not be again. **/
	public var largestAcknowledged:Float = -1.0;

	/** How many of `frames` this packet carried; any past them are left from another. **/
	public var frameCount(default, null):Int = 0;

	public final frames:Array<QuicSentFrame> = [];

	public function new() {}

	/** Makes this the packet with that number, sent then, carrying nothing yet. **/
	public function reset(packetNumber:Float, timeSent:Float):Void {
		this.packetNumber = packetNumber;
		this.timeSent = timeSent;
		size = 0;
		ackEliciting = false;
		inFlight = false;
		mtuProbe = false;
		largestAcknowledged = -1.0;
		frameCount = 0;
	}

	/** Records a frame in the packet. **/
	public function add(kind:Int, id:Float, offset:Float, length:Int, fin:Bool):Void {
		if (frameCount < frames.length) {
			frames[frameCount].set(kind, id, offset, length, fin);
		} else {
			frames.push(new QuicSentFrame(kind, id, offset, length, fin));
		}
		frameCount++;
	}

	/** Records a frame that is only its kind. **/
	public inline function addKind(kind:Int):Void {
		add(kind, 0.0, 0.0, 0, false);
	}
}
