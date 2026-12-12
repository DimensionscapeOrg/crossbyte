package crossbyte._internal.quic;

/**
	What a QUIC connection declares and enforces: its transport parameters
	(RFC 9000 §18.2) and the sizes it works with. Times in milliseconds, as
	the transport parameters carry them.

	The defaults are conventional: a 30-second idle timeout, a megabyte of
	connection window, 256 KB per stream, 100 bidirectional streams, and the
	protocol's own ACK delay settings.
**/
final class QuicConnectionConfig {
	/** The versions a client tries (the first) or a server accepts, in preference order. **/
	public var versions:Array<Int> = [QuicVersion.V1];

	/** Bytes in each connection ID this side issues. **/
	public var connectionIdLength:Int = 8;

	public var maxIdleTimeout:Float = 30000.0;
	public var initialMaxData:Float = 1048576.0;
	public var initialMaxStreamDataBidiLocal:Float = 262144.0;
	public var initialMaxStreamDataBidiRemote:Float = 262144.0;
	public var initialMaxStreamDataUni:Float = 262144.0;
	public var initialMaxStreamsBidi:Float = 100.0;
	public var initialMaxStreamsUni:Float = 3.0;
	public var ackDelayExponent:Int = 3;
	public var maxAckDelay:Float = 25.0;
	public var activeConnectionIdLimit:Float = 4.0;

	/** The largest DATAGRAM frame accepted (RFC 9221), or -1 to accept none. **/
	public var maxDatagramFrameSize:Float = -1.0;

	/** The largest UDP payload this side sends until path MTU discovery finds more: 1200, the size every path must carry. **/
	public var maxDatagramSize:Int = 1200;

	/**
		The largest UDP payload path MTU discovery tries, or 0 for none: 1452
		is what a 1500-byte Ethernet frame carries under IPv6's header.
	**/
	public var pathMtuCeiling:Int = 1452;

	public function new() {}
}
