package crossbyte.net;

/**
	Tagged union exposing the concrete transport wrapped by a `NetConnection`.

	Which cases there are depends on the target (a page has `TCP` and
	`WEBRTC` only), and the list grows as CrossByte takes a transport on:
	match one with a `default` case, so a transport added later is one more
	case to handle rather than a switch that no longer compiles.
**/
enum Transport {
	/** TCP stream socket transport. */
	TCP(socket:Socket);
	// Only TCP and WebRTC survive in a browser, and the TCP there is a
	// WebSocket underneath. The rest need a listening socket, UDP, or an OS
	// IPC channel, and a page has none of them.
	#if !(js && !nodejs)
	/** Plain datagram socket transport. */
	UDP(socket:DatagramSocket);
	/** WebSocket transport. */
	WEBSOCKET(socket:WebSocket);
	/** Reliable datagram transport. */
	RUDP(socket:ReliableDatagramSocket);
	#end
	#if !js
	/** Local IPC transport. */
	LOCAL(connection:crossbyte.ipc.LocalConnection);
	#end
	/**
		WebRTC transport: the peer connection and the two data channels a
		`webrtc+ws://` or `webrtc+wss://` connection runs on.
	**/
	WEBRTC(channels:crossbyte.net.rtc.PeerChannels);
}
