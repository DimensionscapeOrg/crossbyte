package crossbyte._internal.quic;

/** One range to send, as `QuicSendBuffer.next` hands it out. **/
final class QuicChunk {
	public var offset:Float = 0.0;
	public var length:Int = 0;
	public var fin:Bool = false;

	public function new() {}
}
