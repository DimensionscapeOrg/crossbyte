package crossbyte.net._internal;

import crossbyte.core.CrossByte;
import crossbyte.errors.ArgumentError;
import crossbyte.errors.IOError;
import crossbyte.events.TickEvent;
import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import crossbyte.io.Endian;
import crossbyte.net.DeliveryMode;
import crossbyte.net.FrameCodec;
import crossbyte.net.INetConnection;
import crossbyte.net.NetConnection;
import crossbyte.net.NetConnectionBase;
import crossbyte.net.Protocol;
import crossbyte.net.Reason;
import crossbyte.net.Transport;
import crossbyte.net.rtc.PeerChannels;
#if cpp
import crossbyte.net.LocalAddress;
import crossbyte.net.ice.IceCandidate;
import crossbyte.net.rtc.DataChannel;
import crossbyte.net.rtc.PeerConnection;
import crossbyte.net.rtc.PeerConnectionHost;
import crossbyte.net.rtc.PeerDescription.CandidateDescription;
import crossbyte.net.rtc.SessionDescription;
#end

/**
	A `NetConnection` over two WebRTC data channels, negotiated over a
	signalling `NetConnection`.

	## Signalling

	One JSON object a frame, each frame a `FrameCodec` frame (a four byte big
	endian length, then the UTF-8 text), over whatever the signalling
	connection is: the WebSocket a `webrtc+ws://` or `webrtc+wss://` URI
	names, or a connection the application already had. The objects are the
	ones a browser's API already speaks, `RTCSessionDescriptionInit` and
	`RTCIceCandidateInit`:

	- `{"type": "offer", "sdp": ...}`, from the side that offers, which is the
	  one that dials;
	- `{"type": "answer", "sdp": ...}`, back;
	- `{"type": "candidate", "candidate": "candidate:...", "sdpMid": ...}`,
	  either way, for a candidate found after the description went;
	- `{"type": "error", "message": ...}`, from the answering side, when it
	  will not answer (a host at its limit), before it closes.

	A type this does not know is skipped. The signalling connection is closed
	once both channels are open, or once the connection fails: it carried
	the exchange and has nothing more to do, and a server holding it would
	hold a socket a player for nothing.

	## The unreliable channel's messages

	Each starts with a byte saying what it is: 0, an unreliable message,
	whose payload follows; 1, a sequenced one, followed by its channel (one
	byte) and its sequence number (two bytes, big endian, wrapping), then
	its payload. A sequenced message that is not newer than the last one
	delivered on its channel (RFC 1982 serial arithmetic) is dropped. Any
	other first byte is dropped too.
**/
@:noCompletion
@:allow(crossbyte.net)
class RTCConnection extends NetConnectionBase implements INetConnection {
	public var remoteAddress(get, never):String;
	public var remotePort(get, never):Int;
	public var localAddress(get, never):String;
	public var localPort(get, never):Int;
	public var connected(get, never):Bool;
	public var readEnabled(get, set):Bool;
	public var onData(get, set):ByteArrayInput->Void;
	public var onClose(get, set):Reason->Void;
	public var onError(get, set):Reason->Void;
	public var onReady(get, set):Void->Void;

	/** The peer connection and its two channels, as `Transport.WEBRTC` carries them. **/
	public var channels(default, null):PeerChannels;

	/** The largest signalling frame read: a browser's offer is a few kilobytes. **/
	@:noCompletion private static inline var MAX_SIGNAL:Int = 64 * 1024;

	/**
		The most bytes of reliable messages held while nobody reads (before
		the connection is up, or with `readEnabled` off), past which the
		connection ends with `Reason.Overflow`: what a peer that sends
		without being read can make this side keep.
	**/
	@:noCompletion private static inline var MAX_HELD:Int = 8 * 1024 * 1024;

	/** Candidates the answering side keeps from before the offer arrives. **/
	@:noCompletion private static inline var MAX_EARLY_CANDIDATES:Int = 32;

	@:noCompletion private static inline var KIND_UNRELIABLE:Int = 0;
	@:noCompletion private static inline var KIND_SEQUENCED:Int = 1;
	@:noCompletion private static inline var SEQUENCED_HEADER:Int = 4;

	/**
		What a page's `RTCDataChannel` holds before `send` throws: Chrome's
		16 MiB. Natively, `SctpDataTransfer.MAX_BUFFERED`.
	**/
	@:noCompletion private static inline var BROWSER_MAX_BUFFERED:Int = 16 * 1024 * 1024;

	@:noCompletion private var __onData:ByteArrayInput->Void = __noopData;
	@:noCompletion private var __onClose:Reason->Void = __noopClose;
	@:noCompletion private var __onError:Reason->Void = __noopError;
	@:noCompletion private var __onReady:Void->Void = __noopReady;
	@:noCompletion private var __reading:Bool = false;
	/** Both channels open, and the connection told so. **/
	@:noCompletion private var __up:Bool = false;
	/** Whether this side offers: the one that dials. **/
	@:noCompletion private var __offering:Bool;
	@:noCompletion private var __runtime:Null<CrossByte>;
	@:noCompletion private var __startedAt:Float;
	@:noCompletion private var __tick:Null<TickEvent->Void> = null;

	@:noCompletion private var __signalling:Null<NetConnection> = null;
	@:noCompletion private var __frames:FrameCodec;
	/** Whether this side's description has gone to the peer, after which a candidate found goes on its own. **/
	@:noCompletion private var __described:Bool = false;
	/** Whether the exchange is done: the answer arrived, or went. A signalling close after it ends nothing. **/
	@:noCompletion private var __answered:Bool = false;
	/** The signalling connection's peer, which is this one's until a path is found. **/
	@:noCompletion private var __signalAddress:String = "";
	@:noCompletion private var __signalPort:Int = 0;

	@:noCompletion private var __held:Null<Array<ByteArray>> = null;
	@:noCompletion private var __heldBytes:Int = 0;
	@:noCompletion private var __delivering:Bool = false;

	/** The next sequence number to send on each sequenced channel, made at the first. **/
	@:noCompletion private var __sendSequence:Null<Array<Int>> = null;
	/** The last sequence number delivered on each, or -1 for none yet. **/
	@:noCompletion private var __receiveSequence:Null<Array<Int>> = null;

	/**
		The host's: told once the connection is up, and once it has gone,
		up or not, whatever the application set as `onClose`.
	**/
	@:noCompletion private var __onUp:Null<RTCConnection->Void> = null;
	@:noCompletion private var __onGone:Null<RTCConnection->Void> = null;

	#if cpp
	@:noCompletion private var __peer:Null<PeerConnection> = null;
	@:noCompletion private var __reliable:Null<DataChannel> = null;
	@:noCompletion private var __unreliable:Null<DataChannel> = null;
	@:noCompletion private var __peers:Null<PeerConnectionHost> = null;
	@:noCompletion private var __earlyCandidates:Null<Array<String>> = null;
	#elseif (js && !nodejs)
	@:noCompletion private var __peer:Dynamic = null;
	@:noCompletion private var __reliable:Dynamic = null;
	@:noCompletion private var __unreliable:Dynamic = null;
	@:noCompletion private var __roomBelow:Int = 0;
	#end

	/**
		A connection that offers over `signalling`, to the host at its other
		end, which is at `address` and `port` when the URI said so: a page's
		WebSocket does not say where it is connected. Refused where WebRTC
		cannot run, before anything is made.
	**/
	public static function dial(signalling:NetConnection, ?address:String, port:Int = 0):RTCConnection {
		__requireSupport();
		if (signalling == null) {
			throw new ArgumentError("A WebRTC connection needs a connection to signal over.");
		}
		var connection = new RTCConnection(true);
		if (address != null) {
			connection.__signalAddress = address;
			connection.__signalPort = port;
		}
		connection.__signal(signalling);
		return connection;
	}

	#if cpp
	/**
		A connection that answers the offer arriving on `signalling`, on
		`peers`' socket: a `NetHost`'s. `onUp` is told once it is up, and
		`onGone` once it has gone, up or not.
	**/
	public static function answer(signalling:NetConnection, peers:PeerConnectionHost, connectTimeout:Float, onUp:RTCConnection->Void,
			onGone:RTCConnection->Void):RTCConnection {
		var connection = new RTCConnection(false);
		connection.__peers = peers;
		connection.__onUp = onUp;
		connection.__onGone = onGone;
		connection.channels.connectTimeout = connectTimeout;
		connection.__signal(signalling);
		return connection;
	}
	#end

	/**
		Tells a peer over `signalling` that the host will not answer it (an
		`error` message, which its connection fails with), and closes
		`signalling` once that has gone: after this pass, which is when a
		TCP connection's sends go.
	**/
	public static function refuse(signalling:NetConnection, message:String):Void {
		signalling.onData = null;
		signalling.onClose = null;
		signalling.onError = null;
		final text = new ByteArray();
		text.writeUtfBytes(haxe.Json.stringify({type: "error", message: message}));
		try {
			signalling.send(FrameCodec.encode(text));
		} catch (_:Dynamic) {}
		final runtime:Null<CrossByte> = CrossByte.__currentOrNull();
		if (runtime == null || !runtime.post(() -> signalling.close())) {
			signalling.close();
		}
	}

	@:noCompletion private static function __requireSupport():Void {
		if (!PeerChannels.isSupported) {
			throw new ArgumentError(#if (js && !nodejs) "WebRTC needs RTCPeerConnection, which this page has not got."
				#else "WebRTC runs natively, where PeerConnection's DTLS has mbedTLS, and in a browser; not on this target. Check PeerChannels.isSupported." #end);
		}
	}

	private function new(offering:Bool) {
		protocol = WEBRTC;
		__holdsOutput = true;
		__paces = true;
		__offering = offering;
		__runtime = CrossByte.__currentOrNull();
		__startedAt = haxe.Timer.stamp();
		__frames = new FrameCodec(MAX_SIGNAL);
		channels = @:privateAccess new PeerChannels();
		__tick = __onTick;
		if (__runtime != null) {
			__runtime.addEventListener(TickEvent.TICK, __tick);
		}
	}

	public inline function expose():Transport {
		return WEBRTC(channels);
	}

	// ------------------------------------------------------------------
	// Signalling
	// ------------------------------------------------------------------

	@:noCompletion private function __signal(signalling:NetConnection):Void {
		__signalling = signalling;
		signalling.onData = __readSignal;
		signalling.onClose = __signallingClosed;
		signalling.onError = __signallingFailed;
		signalling.readEnabled = true;
		if (__offering) {
			if (signalling.connected) {
				__offer();
			} else {
				signalling.onReady = __offer;
			}
		}
	}

	@:noCompletion private function __readSignal(input:ByteArrayInput):Void {
		final available:Int = input.bytesAvailable;
		if (available <= 0) {
			return;
		}
		final chunk = new ByteArray();
		(cast input : ByteArray).readBytes(chunk, 0, available);
		__frames.feed(chunk);
		while (!__ended && __signalling != null) {
			var frame:Null<ByteArray>;
			try {
				frame = __frames.next();
			} catch (error:Dynamic) {
				__fail(Reason.Error("The signalling connection sent a frame too large to be signalling: " + Std.string(error)));
				return;
			}
			if (frame == null) {
				return;
			}
			var message:Dynamic;
			try {
				frame.position = 0;
				message = haxe.Json.parse(frame.readUtfBytes(frame.length));
			} catch (_:Dynamic) {
				__fail(Reason.Error("The signalling connection sent something that is not a JSON object."));
				return;
			}
			__onSignal(message);
		}
	}

	/** One signalling message; see the class notes. **/
	@:noCompletion private function __onSignal(message:Dynamic):Void {
		if (message == null || !Std.isOfType(message.type, String)) {
			return;
		}
		final type:String = message.type;
		switch (type) {
			case "answer" if (__offering):
				if (!Std.isOfType(message.sdp, String)) {
					__fail(Reason.Error("The answer carried no SDP."));
					return;
				}
				__answered = true;
				__accept(message.sdp);
			case "offer" if (!__offering):
				if (!Std.isOfType(message.sdp, String)) {
					__fail(Reason.Error("The offer carried no SDP."));
					return;
				}
				__answer(message.sdp);
			case "candidate":
				if (Std.isOfType(message.candidate, String)) {
					__addCandidate(message.candidate, Std.isOfType(message.sdpMid, String) ? message.sdpMid : null);
				}
			case "error":
				final said:String = Std.isOfType(message.message, String) ? message.message : "no reason given";
				__fail(Reason.Error("The host refused the WebRTC connection: " + said));
			default:
		}
	}

	/**
		Where the signalling connection's peer is, where it says: a page's
		WebSocket refuses to, and then what the URI said stays.
	**/
	@:noCompletion private function __readSignalAddress(signalling:NetConnection):Void {
		try {
			final address:String = signalling.remoteAddress;
			if (address != null && address.length > 0) {
				__signalAddress = address;
				__signalPort = signalling.remotePort;
			}
		} catch (_:Dynamic) {}
	}

	@:noCompletion private function __sendSignal(message:Dynamic):Void {
		final signalling = __signalling;
		if (signalling == null) {
			return;
		}
		final text = new ByteArray();
		text.writeUtfBytes(haxe.Json.stringify(message));
		try {
			signalling.send(FrameCodec.encode(text));
		} catch (error:Dynamic) {
			__fail(Reason.Error("The signalling connection would not carry the exchange: " + Std.string(error)));
		}
	}

	/** A candidate this side found after its description went, sent on its own. **/
	@:noCompletion private function __trickle(line:String, mid:Null<String>):Void {
		if (!__described || __up || __ended) {
			return;
		}
		__sendSignal({type: "candidate", candidate: line, sdpMid: mid});
	}

	@:noCompletion private function __signallingClosed(reason:Reason):Void {
		__signalling = null;
		// Once the answer is in, or out, the connection carries on without it:
		// the host closes its end as soon as the channels are open, which can
		// be before this end has heard so.
		if (__answered || __up || __ended) {
			return;
		}
		__fail(reason == Reason.Closed ? Reason.Error("The signalling connection closed before the WebRTC connection was up.") : reason);
	}

	@:noCompletion private function __signallingFailed(reason:Reason):Void {
		if (__answered || __up || __ended) {
			return;
		}
		__fail(reason);
	}

	/** Lets go of the signalling connection, which has done its part, and closes it. **/
	@:noCompletion private function __dropSignalling():Void {
		final signalling = __signalling;
		if (signalling == null) {
			return;
		}
		__signalling = null;
		signalling.onData = null;
		signalling.onClose = null;
		signalling.onError = null;
		signalling.onReady = null;
		try {
			signalling.close();
		} catch (_:Dynamic) {}
	}

	// ------------------------------------------------------------------
	// Coming up, and going
	// ------------------------------------------------------------------

	@:noCompletion private function __onTick(_:TickEvent):Void {
		if (__up || __ended) {
			__stopTicking();
			return;
		}
		final limit:Float = channels.connectTimeout;
		if (limit > 0 && haxe.Timer.stamp() - __startedAt >= limit) {
			__fail(Reason.Timeout);
		}
	}

	@:noCompletion private function __stopTicking():Void {
		if (__tick != null && __runtime != null) {
			__runtime.removeEventListener(TickEvent.TICK, __tick);
		}
		__tick = null;
	}

	/** Both channels are open: the signalling goes, and the connection is up. **/
	@:noCompletion private function __becomeUp():Void {
		if (__up || __ended) {
			return;
		}
		__up = true;
		__stopTicking();
		__dropSignalling();
		__notifyReady();
		final onUp = __onUp;
		__onUp = null;
		if (onUp != null) {
			// Accepted: the host hands it on, as an accepted socket is, and
			// its onReady (set by then or not) is not told.
			onUp(this);
		} else {
			__onReady();
		}
		__deliverHeld();
	}

	/**
		An error that ends the connection: `onError`, then `onClose`, with
		`reason`, and everything it held let go.
	**/
	@:noCompletion private function __fail(reason:Reason):Void {
		if (__ended) {
			return;
		}
		if (__failure == null) {
			__failure = reason;
		}
		__notifyClose(reason);
		__onError(reason);
		__end(reason);
	}

	public function close():Void {
		__closeWith(Reason.Closed);
	}

	override public function __closeWith(reason:Reason):Void {
		// From another thread, on the connection's runtime; see `NetConnection.close`.
		final runtime:Null<CrossByte> = __runtime;
		if (RuntimeHandOff.offThread(runtime) && runtime.post(() -> __closeWith(reason))) {
			return;
		}
		__end(reason);
	}

	/** Over: `onClose` once, and the peer connection, its channels and the signalling closed. **/
	@:noCompletion private function __end(reason:Reason):Void {
		if (__ended) {
			return;
		}
		__ended = true;
		__reading = false;
		__held = null;
		__heldBytes = 0;
		__stopTicking();
		__dropSignalling();
		__closePeer();
		final gone = __onGone;
		__onUp = null;
		__onGone = null;
		if (gone != null) {
			gone(this);
		}
		__notifyClose(reason);
		__onClose(reason);
	}

	/**
		What the peer connection ended with, as a `Reason`: the peer closing
		it is `Closed`, a peer that stopped answering consent checks is
		`Timeout`, and anything else an error with what it said.
	**/
	@:noCompletion private static function __reasonFor(said:String):Reason {
		if (said == null) {
			return Reason.Closed;
		}
		if (said.indexOf("consent") >= 0 || said.indexOf("did not become ready within") >= 0) {
			return Reason.Timeout;
		}
		if (StringTools.startsWith(said, "The peer shut") || StringTools.startsWith(said, "The peer aborted")
			|| StringTools.startsWith(said, "The peer closed")) {
			return Reason.Closed;
		}
		return Reason.Error(said);
	}

	/** The peer connection went: before the connection was up, a failure; after, its end. **/
	@:noCompletion private function __peerEnded(reason:Reason):Void {
		if (__ended) {
			return;
		}
		if (!__up) {
			__fail(reason == Reason.Closed ? Reason.Error("The peer connection closed before the connection was up.") : reason);
		} else if (reason == Reason.Closed) {
			__end(reason);
		} else {
			__fail(reason);
		}
	}

	// ------------------------------------------------------------------
	// Arriving
	// ------------------------------------------------------------------

	/** A reliable message, valid during the call. **/
	@:noCompletion private function __arriveReliable(payload:ByteArray):Void {
		if (__ended) {
			return;
		}
		inTimestamp = __uptime();
		if (!__up || !__reading || __held != null) {
			__hold(payload);
			return;
		}
		__hand(payload, 0);
	}

	/** A message on the unreliable channel, valid during the call: its header read, and dropped if stale. **/
	@:noCompletion private function __arriveUnreliable(payload:ByteArray):Void {
		if (__ended) {
			return;
		}
		final length:Int = payload.length;
		if (length < 1) {
			return;
		}
		payload.position = 0;
		final kind:Int = payload.readUnsignedByte();
		var offset:Int = 1;
		if (kind == KIND_SEQUENCED) {
			if (length < SEQUENCED_HEADER) {
				return;
			}
			payload.endian = Endian.BIG_ENDIAN;
			final channel:Int = payload.readUnsignedByte();
			final sequence:Int = payload.readUnsignedShort();
			if (!__newer(channel, sequence)) {
				return;
			}
			offset = SEQUENCED_HEADER;
		} else if (kind != KIND_UNRELIABLE) {
			return;
		}
		inTimestamp = __uptime();
		// Nobody reading: lost, as a datagram nobody reads is. Held, it would
		// be delivered stale, and it was sent to be dropped rather than late.
		if (!__up || !__reading || __held != null) {
			return;
		}
		__hand(payload, offset);
	}

	/** Whether `sequence` is newer than the last delivered on `channel`, which it then is. **/
	@:noCompletion private function __newer(channel:Int, sequence:Int):Bool {
		if (__receiveSequence == null) {
			__receiveSequence = [for (_ in 0...DeliveryMode.CHANNELS) -1];
		}
		final last:Int = __receiveSequence[channel];
		if (last >= 0) {
			final ahead:Int = (sequence - last) & 0xFFFF;
			if (ahead == 0 || ahead >= 0x8000) {
				return false;
			}
		}
		__receiveSequence[channel] = sequence;
		return true;
	}

	/**
		To `onData`: the arrival itself, from `offset`, for a reader that
		keeps nothing (an `RPCSession`), and otherwise a copy that is the
		reader's to keep. A header is never handed on.
	**/
	@:noCompletion private function __hand(payload:ByteArray, offset:Int):Void {
		if (__borrowsInput && offset == 0) {
			payload.position = 0;
			__onData(payload);
			return;
		}
		final message = new ByteArray();
		final length:Int = payload.length - offset;
		if (length > 0) {
			message.writeBytes(payload, offset, length);
		}
		message.position = 0;
		__onData(message);
	}

	/** A reliable message nobody is reading yet, kept until somebody is. **/
	@:noCompletion private function __hold(payload:ByteArray):Void {
		if (__held == null) {
			__held = [];
		}
		final copy = new ByteArray();
		if (payload.length > 0) {
			copy.writeBytes(payload, 0, payload.length);
		}
		copy.position = 0;
		__heldBytes += copy.length;
		__held.push(copy);
		if (__heldBytes > MAX_HELD) {
			__fail(Reason.Overflow);
		}
	}

	/** What arrived while nobody read, in order, while somebody does. **/
	@:noCompletion private function __deliverHeld():Void {
		if (__delivering) {
			return;
		}
		__delivering = true;
		while (__held != null && __up && __reading && !__ended) {
			if (__held.length == 0) {
				__held = null;
				__heldBytes = 0;
				break;
			}
			final message = __held.shift();
			__heldBytes -= message.length;
			message.position = 0;
			__onData(message);
		}
		__delivering = false;
	}

	// ------------------------------------------------------------------
	// Sending
	// ------------------------------------------------------------------

	@:noCompletion private function __requireUp():Void {
		if (__ended) {
			throw new IOError("This WebRTC connection has closed.");
		}
		if (!__up) {
			throw new IOError("This WebRTC connection is not up yet: send once onReady has been called.");
		}
	}

	public function send(data:ByteArray):Void {
		__requireUp();
		__sendReliable(data);
		outTimestamp = __uptime();
		__noteOutput();
	}

	override public function __takesDelivery():Bool {
		return true;
	}

	/** `RELIABLE` on the reliable channel; anything else on the other, with its header. **/
	override public function __sendWith(data:ByteArray, delivery:DeliveryMode):Void {
		if (delivery == DeliveryMode.RELIABLE) {
			send(data);
			return;
		}
		__requireUp();
		final length:Int = data == null ? 0 : data.length;
		final message = new ByteArray();
		message.endian = Endian.BIG_ENDIAN;
		if (delivery.isSequenced) {
			final channel:Int = delivery.channel;
			if (__sendSequence == null) {
				__sendSequence = [for (_ in 0...DeliveryMode.CHANNELS) 0];
			}
			final sequence:Int = __sendSequence[channel];
			__sendSequence[channel] = (sequence + 1) & 0xFFFF;
			message.writeByte(KIND_SEQUENCED);
			message.writeByte(channel);
			message.writeShort(sequence);
		} else {
			message.writeByte(KIND_UNRELIABLE);
		}
		if (length > 0) {
			message.writeBytes(data, 0, length);
		}
		message.position = 0;
		__sendUnreliable(message);
		outTimestamp = __uptime();
		__noteOutput();
	}

	override public function __bytesPending():Int {
		return __buffered();
	}

	override public function __bytesQueued():Int {
		return __buffered();
	}

	override public function __queueLimit():Int {
		#if cpp
		return crossbyte.net.rtc._internal.sctp.SctpDataTransfer.MAX_BUFFERED;
		#else
		return BROWSER_MAX_BUFFERED;
		#end
	}

	/** The largest message the peer takes; one larger is refused as it is sent. **/
	override public function __largestSend():Int {
		#if cpp
		return __peer != null ? __peer.maxMessageSize : 0;
		#elseif (js && !nodejs)
		try {
			final size:Null<Float> = __peer != null && __peer.sctp != null ? __peer.sctp.maxMessageSize : null;
			if (size != null && size > 0 && size < 0x7FFFFFFF) {
				return Std.int(size);
			}
		} catch (_:Dynamic) {}
		return 0;
		#else
		return 0;
		#end
	}

	#if (js && !nodejs)
	/** Told by the reliable channel's `bufferedamountlow`. **/
	override public function __whenQueueUnder(below:Int, room:Void->Void):Bool {
		final channel:Dynamic = __reliable;
		if (channel == null) {
			return false;
		}
		channel.bufferedAmountLowThreshold = below;
		channel.onbufferedamountlow = function(_:Dynamic):Void {
			channel.onbufferedamountlow = null;
			room();
		};
		return true;
	}
	#end

	@:noCompletion private inline function __uptime():Float {
		var runtime:Null<CrossByte> = __runtime;
		if (runtime == null) {
			runtime = CrossByte.__currentOrNull();
		}
		return runtime != null ? runtime.uptime : 0.0;
	}

	// ------------------------------------------------------------------
	// The peer connection: natively
	// ------------------------------------------------------------------
	#if cpp
	/** Offers: a peer connection bound here, with the address that reaches the host, and its description sent. **/
	@:noCompletion private function __offer():Void {
		if (__ended || __peer != null) {
			return;
		}
		final signalling = __signalling;
		if (signalling == null) {
			return;
		}
		__readSignalAddress(signalling);
		final peer = new PeerConnection(true);
		__peer = peer;
		@:privateAccess channels.peer = peer;
		peer.readyTimeout = 0;
		peer.onClose = said -> __peerEnded(__reasonFor(said));
		peer.onLocalCandidate = candidate -> __trickle(SessionDescription.writeCandidate(candidate), null);
		try {
			peer.bind(0, __signalAddress != null && __signalAddress.indexOf(":") >= 0 ? "::" : "0.0.0.0");
		} catch (error:Dynamic) {
			__fail(Reason.Error("No UDP socket could be bound for WebRTC: " + Std.string(error)));
			return;
		}
		peer.ready.then(_ -> __openChannels(), _ -> {});
		// A wildcard bind names no address, and a description with none gives
		// the host nothing to check: the one that reaches the host it signals.
		LocalAddress.forDestination(__signalAddress).then(__describeFrom, function(_:String):Void {
			LocalAddress.primary().then(__describeFrom, function(error:String):Void {
				__fail(Reason.Error("No local address reaches the host: " + error));
			});
		});
	}

	@:noCompletion private function __describeFrom(address:String):Void {
		if (__ended || __peer == null || __described) {
			return;
		}
		__peer.addLocalCandidate(IceCandidate.host(address, __peer.localPort));
		__described = true;
		__sendSignal({type: "offer", sdp: SessionDescription.toSdp(__peer.description())});
	}

	/** The host's answer. **/
	@:noCompletion private function __accept(sdp:String):Void {
		if (__peer == null || __ended) {
			return;
		}
		try {
			__peer.connect(SessionDescription.fromSdp(sdp));
		} catch (error:Dynamic) {
			__fail(Reason.Error("The host's answer could not be used: " + Std.string(error)));
		}
	}

	/** Answers the offer, on the host's socket. **/
	@:noCompletion private function __answer(sdp:String):Void {
		if (__peer != null || __ended || __peers == null) {
			return;
		}
		final signalling = __signalling;
		if (signalling != null) {
			__readSignalAddress(signalling);
		}
		var peer:PeerConnection;
		try {
			final offer = SessionDescription.fromSdp(sdp);
			peer = __peers.createConnection(false);
			__peer = peer;
			@:privateAccess channels.peer = peer;
			peer.readyTimeout = 0;
			peer.onClose = said -> __peerEnded(__reasonFor(said));
			peer.onChannel = __channelOpened;
			peer.onLocalCandidate = candidate -> __trickle(SessionDescription.writeCandidate(candidate), null);
			peer.connect(offer);
		} catch (error:Dynamic) {
			__fail(Reason.Error("The offer could not be answered: " + Std.string(error)));
			return;
		}
		__described = true;
		__answered = true;
		__sendSignal({type: "answer", sdp: SessionDescription.toSdp(peer.description())});
		if (__earlyCandidates != null) {
			final early = __earlyCandidates;
			__earlyCandidates = null;
			for (line in early) {
				__addCandidate(line, null);
			}
		}
	}

	@:noCompletion private function __addCandidate(line:String, mid:Null<String>):Void {
		if (__ended || line == null || line.length == 0) {
			return;
		}
		if (__peer == null) {
			// Before the offer: kept for it, a few at most.
			if (!__offering) {
				if (__earlyCandidates == null) {
					__earlyCandidates = [];
				}
				if (__earlyCandidates.length < MAX_EARLY_CANDIDATES) {
					__earlyCandidates.push(line);
				}
			}
			return;
		}
		final candidate:Null<CandidateDescription> = try SessionDescription.readCandidate(line) catch (_:Dynamic) null;
		if (candidate != null) {
			__peer.addRemoteCandidate(candidate);
		}
	}

	/** The offering side opens both channels once the peer connection is up. **/
	@:noCompletion private function __openChannels():Void {
		if (__ended || __peer == null) {
			return;
		}
		try {
			final reliable = __peer.createDataChannel(PeerChannels.RELIABLE_LABEL, true);
			final unreliable = __peer.createDataChannel(PeerChannels.UNRELIABLE_LABEL, false, "", 0);
			__bindChannel(reliable, true);
			__bindChannel(unreliable, false);
			reliable.opened.then(_ -> __channelReady(reliable, true), _ -> {});
			unreliable.opened.then(_ -> __channelReady(unreliable, false), _ -> {});
		} catch (error:Dynamic) {
			__fail(Reason.Error("The data channels could not be opened: " + Std.string(error)));
		}
	}

	/** A channel the offering side opened, on the answering side. **/
	@:noCompletion private function __channelOpened(channel:DataChannel):Void {
		final reliable:Bool = channel.label == PeerChannels.RELIABLE_LABEL;
		if (__ended || (!reliable && channel.label != PeerChannels.UNRELIABLE_LABEL) || (reliable ? __reliable != null : __unreliable != null)) {
			// Not one of the two, or one of them again.
			channel.close();
			return;
		}
		__bindChannel(channel, reliable);
		__channelReady(channel, reliable);
	}

	@:noCompletion private function __bindChannel(channel:DataChannel, reliable:Bool):Void {
		if (reliable) {
			channel.onBytes = __arriveReliable;
			channel.onMessage = text -> __arriveReliable(__utf8(text));
		} else {
			channel.onBytes = __arriveUnreliable;
			channel.onMessage = text -> __arriveUnreliable(__utf8(text));
		}
		channel.onClose = __channelClosed;
	}

	@:noCompletion private function __channelReady(channel:DataChannel, reliable:Bool):Void {
		if (__ended) {
			return;
		}
		if (reliable) {
			__reliable = channel;
			@:privateAccess channels.reliable = channel;
		} else {
			__unreliable = channel;
			@:privateAccess channels.unreliable = channel;
		}
		if (__reliable != null && __unreliable != null) {
			__becomeUp();
		}
	}

	/** Either channel closing ends the connection: neither is any use alone. **/
	@:noCompletion private function __channelClosed():Void {
		if (__ended) {
			return;
		}
		final peer = __peer;
		if (peer != null && peer.closeReason != null) {
			__peerEnded(__reasonFor(peer.closeReason));
			return;
		}
		if (__up) {
			__end(Reason.Closed);
		} else {
			__fail(Reason.Error("A data channel closed before the connection was up."));
		}
	}

	@:noCompletion private function __closePeer():Void {
		final peer = __peer;
		if (peer == null) {
			return;
		}
		__peer = null;
		peer.onClose = _ -> {};
		peer.onChannel = _ -> {};
		peer.onLocalCandidate = _ -> {};
		try {
			peer.close();
		} catch (_:Dynamic) {}
	}

	@:noCompletion private function __sendReliable(data:ByteArray):Void {
		__reliable.sendBytes(data);
	}

	@:noCompletion private function __sendUnreliable(message:ByteArray):Void {
		__unreliable.sendBytes(message);
	}

	@:noCompletion private function __buffered():Int {
		return __reliable != null ? __reliable.bufferedAmount : 0;
	}

	@:noCompletion private function get_remoteAddress():String {
		final pair = __peer != null ? __peer.agent.selectedPair : null;
		return pair != null ? pair.remote.address : __signalAddress;
	}

	@:noCompletion private function get_remotePort():Int {
		final pair = __peer != null ? __peer.agent.selectedPair : null;
		return pair != null ? pair.remote.port : __signalPort;
	}

	@:noCompletion private function get_localAddress():String {
		final pair = __peer != null ? __peer.agent.selectedPair : null;
		return pair != null ? pair.local.address : "";
	}

	@:noCompletion private function get_localPort():Int {
		return __peer != null ? __peer.localPort : 0;
	}

	// ------------------------------------------------------------------
	// The peer connection: in a page
	// ------------------------------------------------------------------
	#elseif (js && !nodejs)
	/** Offers: the page's peer connection, both channels, and its description sent. **/
	@:noCompletion private function __offer():Void {
		if (__ended || __peer != null) {
			return;
		}
		final signalling = __signalling;
		if (signalling == null) {
			return;
		}
		__readSignalAddress(signalling);
		final peer:Dynamic = js.Syntax.code("new RTCPeerConnection({iceServers: []})");
		__peer = peer;
		@:privateAccess channels.peer = peer;
		final reliable:Dynamic = peer.createDataChannel(PeerChannels.RELIABLE_LABEL, {ordered: true});
		final unreliable:Dynamic = peer.createDataChannel(PeerChannels.UNRELIABLE_LABEL, {ordered: false, maxRetransmits: 0});
		__bindChannel(reliable, true);
		__bindChannel(unreliable, false);
		peer.onicecandidate = function(event:Dynamic):Void {
			final candidate:Dynamic = event.candidate;
			if (candidate != null && candidate.candidate != null && candidate.candidate != "") {
				__trickle(candidate.candidate, candidate.sdpMid);
			}
		};
		peer.onconnectionstatechange = function(_:Dynamic):Void {
			if (__peer != peer) {
				return;
			}
			final state:String = peer.connectionState;
			if (state == "failed") {
				__peerEnded(__up ? Reason.Timeout : Reason.Error("No path to the host was found."));
			} else if (state == "closed") {
				__peerEnded(Reason.Closed);
			}
		};
		__promise(peer.createOffer()).then(function(offer:Dynamic):js.lib.Promise<Dynamic> {
			return __promise(peer.setLocalDescription(offer));
		}).then(function(_:Dynamic):Void {
			if (__peer != peer || __ended) {
				return;
			}
			__described = true;
			__sendSignal({type: "offer", sdp: peer.localDescription.sdp});
		}).catchError(function(error:Dynamic):Void {
			if (__peer == peer) {
				__fail(Reason.Error("The page could not make an offer: " + Std.string(error)));
			}
		});
	}

	@:noCompletion private function __accept(sdp:String):Void {
		final peer:Dynamic = __peer;
		if (peer == null || __ended) {
			return;
		}
		__promise(peer.setRemoteDescription({type: "answer", sdp: sdp})).catchError(function(error:Dynamic):Void {
			if (__peer == peer) {
				__fail(Reason.Error("The host's answer could not be used: " + Std.string(error)));
			}
		});
	}

	@:noCompletion private function __answer(sdp:String):Void {
		// A page offers; it answers nothing.
	}

	@:noCompletion private function __addCandidate(line:String, mid:Null<String>):Void {
		final peer:Dynamic = __peer;
		if (peer == null || __ended || line == null || line.length == 0) {
			return;
		}
		__promise(peer.addIceCandidate({candidate: line, sdpMid: mid != null ? mid : "0"})).catchError(function(_:Dynamic):Void {});
	}

	/** A promise the page's API answered with, typed so its `catch` is called by that name. **/
	@:noCompletion private static inline function __promise(promise:Dynamic):js.lib.Promise<Dynamic> {
		return promise;
	}

	@:noCompletion private function __bindChannel(channel:Dynamic, reliable:Bool):Void {
		channel.binaryType = "arraybuffer";
		channel.onopen = function(_:Dynamic):Void {
			if (__ended) {
				return;
			}
			if (reliable) {
				__reliable = channel;
				@:privateAccess channels.reliable = channel;
			} else {
				__unreliable = channel;
				@:privateAccess channels.unreliable = channel;
			}
			if (__reliable != null && __unreliable != null) {
				__becomeUp();
			}
		};
		channel.onmessage = function(event:Dynamic):Void {
			final data:Dynamic = event.data;
			final payload:ByteArray = Std.isOfType(data, String) ? __utf8(data) : ByteArray.fromBytesData(data);
			if (reliable) {
				__arriveReliable(payload);
			} else {
				__arriveUnreliable(payload);
			}
		};
		channel.onclose = function(_:Dynamic):Void {
			if (__ended) {
				return;
			}
			if (__up) {
				__end(Reason.Closed);
			} else {
				__fail(Reason.Error("A data channel closed before the connection was up."));
			}
		};
	}

	@:noCompletion private function __closePeer():Void {
		final peer:Dynamic = __peer;
		if (peer == null) {
			return;
		}
		__peer = null;
		for (channel in [__reliable, __unreliable]) {
			if (channel != null) {
				channel.onopen = null;
				channel.onmessage = null;
				channel.onclose = null;
				channel.onbufferedamountlow = null;
			}
		}
		peer.onicecandidate = null;
		peer.onconnectionstatechange = null;
		try {
			peer.close();
		} catch (_:Dynamic) {}
	}

	@:noCompletion private function __sendReliable(data:ByteArray):Void {
		__sendOn(__reliable, data);
	}

	@:noCompletion private function __sendUnreliable(message:ByteArray):Void {
		__sendOn(__unreliable, message);
	}

	@:noCompletion private static function __sendOn(channel:Dynamic, data:ByteArray):Void {
		final length:Int = data == null ? 0 : data.length;
		final bytes:haxe.io.Bytes = data;
		channel.send(new js.lib.Uint8Array(bytes.getData(), 0, length));
	}

	@:noCompletion private function __buffered():Int {
		var total:Int = 0;
		if (__reliable != null) {
			total += Std.int(__reliable.bufferedAmount);
		}
		if (__unreliable != null) {
			total += Std.int(__unreliable.bufferedAmount);
		}
		return total;
	}

	/** The pair ICE chose, where the page's browser says; null where it does not. **/
	@:noCompletion private function __selectedPair():Dynamic {
		try {
			final pair:Dynamic = __peer.sctp.transport.iceTransport.getSelectedCandidatePair();
			return pair;
		} catch (_:Dynamic) {
			return null;
		}
	}

	@:noCompletion private function get_remoteAddress():String {
		final pair:Dynamic = __peer != null ? __selectedPair() : null;
		return pair != null && pair.remote != null && pair.remote.address != null ? pair.remote.address : __signalAddress;
	}

	@:noCompletion private function get_remotePort():Int {
		final pair:Dynamic = __peer != null ? __selectedPair() : null;
		return pair != null && pair.remote != null && pair.remote.port != null ? pair.remote.port : __signalPort;
	}

	@:noCompletion private function get_localAddress():String {
		final pair:Dynamic = __peer != null ? __selectedPair() : null;
		return pair != null && pair.local != null && pair.local.address != null ? pair.local.address : "";
	}

	@:noCompletion private function get_localPort():Int {
		final pair:Dynamic = __peer != null ? __selectedPair() : null;
		return pair != null && pair.local != null && pair.local.port != null ? pair.local.port : 0;
	}

	// ------------------------------------------------------------------
	// Nowhere: refused as it is made (see `__requireSupport`)
	// ------------------------------------------------------------------
	#else
	@:noCompletion private function __offer():Void {}

	@:noCompletion private function __accept(sdp:String):Void {}

	@:noCompletion private function __answer(sdp:String):Void {}

	@:noCompletion private function __addCandidate(line:String, mid:Null<String>):Void {}

	@:noCompletion private function __closePeer():Void {}

	@:noCompletion private function __sendReliable(data:ByteArray):Void {}

	@:noCompletion private function __sendUnreliable(message:ByteArray):Void {}

	@:noCompletion private function __buffered():Int {
		return 0;
	}

	@:noCompletion private function get_remoteAddress():String {
		return __signalAddress;
	}

	@:noCompletion private function get_remotePort():Int {
		return __signalPort;
	}

	@:noCompletion private function get_localAddress():String {
		return "";
	}

	@:noCompletion private function get_localPort():Int {
		return 0;
	}
	#end

	/** A text message the peer sent, as the bytes of its UTF-8. **/
	@:noCompletion private static function __utf8(text:String):ByteArray {
		final bytes = new ByteArray();
		if (text != null && text.length > 0) {
			bytes.writeUtfBytes(text);
		}
		bytes.position = 0;
		return bytes;
	}

	// ------------------------------------------------------------------
	// The callbacks
	// ------------------------------------------------------------------

	@:noCompletion private inline function get_connected():Bool {
		return __up && !__ended;
	}

	@:noCompletion private inline function get_readEnabled():Bool {
		return __reading;
	}

	@:noCompletion private function set_readEnabled(value:Bool):Bool {
		if (__ended) {
			return __reading = false;
		}
		__reading = value;
		if (value && __held != null) {
			__deliverHeld();
		}
		return value;
	}

	@:noCompletion private inline function get_onData():ByteArrayInput->Void {
		return __onData;
	}

	@:noCompletion private inline function set_onData(v:ByteArrayInput->Void):ByteArrayInput->Void {
		// A reader set now keeps what it is handed unless it says otherwise
		// after (see `__borrowsInput`), as an RPCSession does.
		__borrowsInput = false;
		return __onData = (v != null) ? v : __noopData;
	}

	@:noCompletion private inline function get_onClose():Reason->Void {
		return __onClose;
	}

	@:noCompletion private inline function set_onClose(v:Reason->Void):Reason->Void {
		return __onClose = (v != null) ? v : __noopClose;
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function set_onError(v:Reason->Void):Reason->Void {
		return __onError = (v != null) ? v : __noopError;
	}

	@:noCompletion private inline function get_onReady():Void->Void {
		return __onReady;
	}

	@:noCompletion private inline function set_onReady(v:Void->Void):Void->Void {
		return __onReady = (v != null) ? v : __noopReady;
	}

	@:noCompletion private static inline function __noopReady():Void {}

	@:noCompletion private static inline function __noopData(_:ByteArrayInput):Void {}

	@:noCompletion private static inline function __noopClose(_:Reason):Void {}

	@:noCompletion private static inline function __noopError(_:Reason):Void {}
}
