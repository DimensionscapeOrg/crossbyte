# WebRTC behind NetConnection

A WebRTC data channel is the one way a page can send a message that may arrive out of order or not at all. A
`NetConnection` over WebRTC gives a browser player the lossy channel a native client gets from reliable UDP
(`rudp://`), behind the same API: `send` is reliable and ordered, and an RPC call given `DeliveryMode.UNRELIABLE` or
`DeliveryMode.sequenced` goes on a channel that retransmits nothing.

It runs natively, over `PeerConnection`, and in a browser, over the page's `RTCPeerConnection`. Elsewhere (the jvm,
Node, HashLink, Neko, the interpreter) `PeerChannels.isSupported` is false and a WebRTC URI is refused as it is made.

## Dialling

```haxe
import crossbyte.io.ByteArray;
import crossbyte.net.NetConnection;

var connection = new NetConnection("webrtc+wss://play.example.com/rtc");
connection.onReady = () -> {
	var hello = new ByteArray();
	hello.writeUtfBytes("hello");
	connection.send(hello);
};
connection.onClose = reason -> trace("closed: " + reason);
```

`webrtc+wss://play.example.com/rtc` is `wss://play.example.com/rtc` with WebRTC on top: the connection opens that
WebSocket, sends an offer over it, takes the host's answer, and is ready once two data channels to the host are open.
The WebSocket is then closed. `webrtc+ws://` signals over `ws://`. The data channels are encrypted either way (DTLS);
the `s` is for the signalling, and a page served over HTTPS can only open `wss://`.

`onReady`, `onError` and `onClose` tell the same story they do over TCP: ready once, and closed once with why.
Closed by either end is `Reason.Closed`; a peer that stopped answering, or a connection not up within
`PeerChannels.connectTimeout` (30 seconds), is `Reason.Timeout`; a host that refused is `Reason.Error` with what it
said.

## Listening

```haxe
// Given certificate:crossbyte.net.Certificate, key:crossbyte.net.Key.
import crossbyte.net.INetConnection;
import crossbyte.net.NetHost;

var host = new NetHost("webrtc+wss://0.0.0.0:7443/rtc", (player:INetConnection) -> {
	player.onData = input -> {};
	player.readEnabled = true;
}, null, null, true, {certificate: certificate, key: key});
```

A WebRTC host listens twice on the URI's port: TCP for the WebSocket its peers signal over, and UDP for their data
channels, which all share one socket (a `PeerConnectionHost`). Open both through the firewall. `onAccept` is given a
peer's connection once its channels are open.

Each peer is told where to send its datagrams: the address the host is bound to, or bound to a wildcard, the one
carrying the default route (`LocalAddress.primary()`). A server whose public address is on no interface, as behind a
cloud's 1:1 NAT, says it:

```haxe
// Given host:crossbyte.net.NetHost.
import crossbyte.net.ice.IceCandidate;

var peers = crossbyte.net.NetHost.toPeerConnectionHost(host);
peers.addLocalCandidate(IceCandidate.host("203.0.113.7", peers.localPort));
```

Behind a proxy that terminates TLS (Caddy, nginx), the host signals over plain `ws://` behind it, and players dial
the proxy:

- the host: `webrtc+ws://0.0.0.0:7000/rtc`, the proxy passing `wss://play.example.com/rtc` to `127.0.0.1:7000`;
- the players: `webrtc+wss://play.example.com/rtc`;
- UDP 7000 reachable directly, since the proxy carries only the WebSocket.

Closing the host stops it taking peers. Those it accepted stay open, and the socket they share closes once the last
of them has.

## The two channels

| What was sent | Channel | Arrives |
| --- | --- | --- |
| `send`, an RPC call | `reliable`: ordered, reliable | once, in order |
| `DeliveryMode.UNRELIABLE` | `unreliable`: unordered, no retransmissions | at most once, in any order |
| `DeliveryMode.sequenced(channel)` | `unreliable` | at most once, and never after a newer one on its channel |

A delivery mode reaches a connection through RPC, as it does over reliable UDP:

```haxe
// Given commands:crossbyte.rpc.RPCCommands.
commands.delivery(crossbyte.net.DeliveryMode.sequenced(0));
```

Each message is delivered to `onData` on its own, whichever channel it came on: a reliable message is not joined to
the next, so a frame never spans two of them. What arrives before anybody reads (before `onAccept` sets a reader, or
with `readEnabled` off) waits, in order, up to 8 MiB; past that the connection ends with `Reason.Overflow`. An
unreliable message nobody is reading is dropped, as a datagram is.

`NetConnection.toPeerChannels` (or `expose()`, which answers `Transport.WEBRTC`) hands over the peer connection and
both channels, for what the connection does not cover: the path ICE chose, statistics, an ICE restart.

## Signalling over a connection you already have

Any connection carries the exchange. A client already connected to its host over a WebSocket, as every client starts,
moves it to WebRTC once the host has agreed to take the offer there:

```haxe
// Given lobby:crossbyte.net.NetConnection, rtcHost:crossbyte.net.NetHost, accepted:crossbyte.net.INetConnection.
import crossbyte.net.NetConnection;
import crossbyte.net.NetHost;

// The client:
var game = NetConnection.fromSignalling(lobby);

// The host, with the connection it accepted from that client:
NetHost.acceptSignalling(rtcHost, accepted);
```

The signalling connection belongs to the WebRTC connection from then on: it is read for the exchange and closed once
the channels are open. `NetHost.fromPeerConnectionHost` makes a WebRTC host from a `PeerConnectionHost` of the
application's own, with any signalling host or none.

The exchange is JSON, one object to a `FrameCodec` frame (a four byte big endian length, then UTF-8), in the shapes a
browser's API already uses:

- `{"type": "offer", "sdp": "..."}` from the client, and `{"type": "answer", "sdp": "..."}` back;
- `{"type": "candidate", "candidate": "candidate:...", "sdpMid": "0"}` either way, for an address found after the
  description went;
- `{"type": "error", "message": "..."}` from a host that will not answer, before it closes.

On the unreliable channel each message starts with a byte saying which it is: 0, unreliable, then the payload; 1,
sequenced, then its channel (one byte) and number (two bytes, big endian, wrapping), then the payload.

## Limits

- A reliable message is at most what the peer takes: 256 KiB from Chrome, 1 MiB from CrossByte. A larger one is
  refused as it is sent, and an RPC call larger than that fails unsent.
- An unreliable message larger than one packet's payload (1,024 bytes as CrossByte sends it natively) is split, and
  lost whole if any piece is. Reliable UDP refuses one that large; here it goes, at that risk.
- A host holds `maxConnections` peers at once (10,000), counting those still coming up, and `maxConnectionsPerAddress`
  from one address; one past either is told so over signalling and counted in `refusedConnections`. A peer has the
  host's `connectTimeout` (30 seconds) from its WebSocket's arrival to open its channels.
- A signalling frame is at most 64 KiB.

A page asks no STUN or TURN server: it reaches the host's address, and the host learns the page's from the checks it
sends. A page whose network lets no UDP out cannot connect; offer it `wss://` as well.
