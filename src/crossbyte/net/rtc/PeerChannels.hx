package crossbyte.net.rtc;

/**
	What a WebRTC `NetConnection` runs on: its peer connection, and the two
	data channels it sends on.

	`NetConnection.expose()` answers `Transport.WEBRTC` with one, and
	`NetConnection.toPeerChannels` hands it over directly. A connection uses
	it whole, so reach in for what it does not cover (the selected ICE
	pair, an ICE restart, statistics) and leave the channels' callbacks
	alone: they are the connection's.

	```haxe
	// Given connection:crossbyte.net.NetConnection.
	var channels = crossbyte.net.NetConnection.toPeerChannels(connection);
	if (channels != null) {
		channels.connectTimeout = 10;
	}
	```

	## The two channels

	- `reliable` is ordered and reliable: what `NetConnection.send` sends,
	  and what an RPC call sends unless it is given a delivery mode.
	- `unreliable` is unordered with no retransmissions (`maxRetransmits`
	  0, RFC 3758's partial reliability): what a `DeliveryMode.UNRELIABLE`
	  or `DeliveryMode.sequenced` message goes on, as it goes on a reliable
	  UDP session's datagrams. A sequenced one carries a channel and a
	  sequence number, and the receiver drops one that arrives after a newer
	  one on its channel.

	The offering side (the client) opens both, labelled `RELIABLE_LABEL`
	and `UNRELIABLE_LABEL`, and the connection is ready once both are open.

	## Where it runs

	In a browser, over the page's `RTCPeerConnection`, and natively over
	`PeerConnection`, whose DTLS needs mbedTLS, which hxcpp links: on the
	jvm, Node, HashLink, Neko and the interpreter `isSupported` is false,
	and a `webrtc+ws://` connection or host is refused as it is made.
**/
class PeerChannels {
	/**
		Whether a WebRTC `NetConnection` or `NetHost` can run here: in a page
		with `RTCPeerConnection`, or natively where `PeerConnection` can.
	**/
	public static var isSupported(get, never):Bool;

	/** The label of the reliable, ordered channel. **/
	public static inline var RELIABLE_LABEL:String = "reliable";

	/** The label of the unordered channel that retransmits nothing. **/
	public static inline var UNRELIABLE_LABEL:String = "unreliable";

	/** The default for `connectTimeout`, in seconds: what `PeerConnection` gives itself to come up. **/
	public static inline var DEFAULT_CONNECT_TIMEOUT:Float = 30.0;

	/**
		The peer connection under both channels, once there is one: when the
		signalling connection is up, on the side that offers, and when the
		offer has arrived, on the side that answers. Null until then.
	**/
	public var peer(default, null):Null<#if (js && !nodejs) js.html.rtc.PeerConnection #else PeerConnection #end> = null;

	/** The reliable, ordered channel, once it is open; null until then. **/
	public var reliable(default, null):Null<#if (js && !nodejs) js.html.rtc.DataChannel #else DataChannel #end> = null;

	/** The unordered channel that retransmits nothing, once it is open; null until then. **/
	public var unreliable(default, null):Null<#if (js && !nodejs) js.html.rtc.DataChannel #else DataChannel #end> = null;

	/**
		How long, in seconds, the connection has to come up from when it was
		made: the signalling connection, the offer and its answer, a path
		found, DTLS, SCTP and both channels open. 30 unless changed, 0 for
		no deadline. Past it the connection fails with `Reason.Timeout`. Read
		at each check, so it can be set just after the connection is made.
	**/
	public var connectTimeout:Float = DEFAULT_CONNECT_TIMEOUT;

	@:allow(crossbyte.net)
	private function new() {}

	private static function get_isSupported():Bool {
		#if (js && !nodejs)
		return js.Syntax.code("typeof RTCPeerConnection !== 'undefined'");
		#elseif cpp
		return PeerConnection.isSupported;
		#else
		return false;
		#end
	}
}
