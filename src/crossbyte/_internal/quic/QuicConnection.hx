package crossbyte._internal.quic;

import crossbyte._internal.quic.tls.QuicTls;
import crossbyte._internal.quic.tls.QuicTlsClient;
import crossbyte._internal.quic.tls.QuicTlsClientConfig;
import crossbyte._internal.quic.tls.TlsError;
import haxe.io.Bytes;
#if !(js && !nodejs)
import crossbyte._internal.quic.tls.QuicTlsServer;
import crossbyte._internal.quic.tls.QuicTlsServerConfig;
#end

/**
	One QUIC connection (RFC 9000, 9001, 9002), with no sockets and no clock
	of its own: datagrams go in through `receive`, come out of `send`, and
	`timeout` says when `onTimeout` is next due. The endpoint that owns the
	UDP socket, or a test's simulated network, does the rest. This is the
	shape quiche and ngtcp2 have, and it lets a test drive two connections
	through loss, delay and reordering on a clock of its own.

	A connection does the handshake through `QuicTls` across the Initial,
	Handshake and 1-RTT packet number spaces; reliable, flow-controlled
	streams; acknowledgements; loss recovery (`QuicRecovery`) and congestion
	control (`QuicCongestion`); key updates; and the close, draining and idle timeout
	that end it. A client also follows Version Negotiation and Retry.
	Times are seconds, as `haxe.Timer.stamp()` gives them.
**/
class QuicConnection {
	public static inline var HANDSHAKING:Int = 0;
	public static inline var ESTABLISHED:Int = 1;
	public static inline var CLOSING:Int = 2;
	public static inline var DRAINING:Int = 3;
	public static inline var CLOSED:Int = 4;

	static inline var INITIAL:Int = 0;
	static inline var HANDSHAKE:Int = 1;
	static inline var APPLICATION:Int = 2;

	/** A packet number space's received numbers are kept as at most this many ranges. **/
	static inline var MAX_ACK_RANGES:Int = 32;

	/** Packets of acknowledgements alone sent before one carries a PING as well. **/
	static inline var ACK_ONLY_BEFORE_PING:Int = 20;

	/**
		The least 1-RTT packets between two packet numbers left out; up to
		1,020 more, at random. Each leaves a gap in the peer's ACK ranges, so
		not so often that a fast sender fills them with gaps.
	**/
	static inline var SKIP_MIN:Int = 256;

	/** CRYPTO data held out of order past what TLS has read, before it is CRYPTO_BUFFER_EXCEEDED. **/
	static inline var MAX_CRYPTO_BUFFER:Int = 65536;

	public final isServer:Bool;
	public final config:QuicConnectionConfig;
	public var version(default, null):Int;
	public var state(default, null):Int = HANDSHAKING;

	/** The connection ID this side issued first, which the peer addresses packets to. **/
	public var localCid(default, null):Bytes;

	/** The connection ID packets to the peer carry. **/
	public var remoteCid(default, null):Bytes;

	/** The destination connection ID of the client's very first Initial. **/
	public var originalDcid(default, null):Bytes;

	public var tls(default, null):QuicTls;
	public var handshakeComplete(default, null):Bool = false;
	public var handshakeConfirmed(default, null):Bool = false;
	public var peerParameters(default, null):Null<QuicTransportParameters> = null;

	/** Why the connection closed: the error code, whether it was the application's, the reason, and whether the peer sent it. **/
	public var closeCode(default, null):Float = 0.0;

	public var closeApplication(default, null):Bool = false;
	public var closeReason(default, null):String = "";
	public var closedByPeer(default, null):Bool = false;

	/** The 1-RTT key phase this side sends with: 0 or 1, flipped by each key update. **/
	public var keyPhase(default, null):Int = 0;

	public var onHandshake:Null<Void->Void> = null;
	public var onStream:Null<QuicStream->Void> = null;
	/**
		Called once, when the connection is over for the application: the
		peer closed it, it failed, it sat idle too long, or this side closed
		it. The closing or draining period after that (RFC 9000 §10.2) is the
		protocol's business, and `isClosed` says when it is done.
	**/
	public var onClosed:Null<Void->Void> = null;
	public var onDatagram:Null<Bytes->Void> = null;

	/** Called when the peer allows more streams than it did: `openStream` may work where it did not. **/
	public var onStreamsAllowed:Null<Void->Void> = null;

	/** Called when the application has made something to send (a write, a close), outside `receive` and `onTimeout`: the endpoint sends soon after. **/
	public var onWake:Null<Void->Void> = null;

	/**
		Whether to PING the peer when nothing has passed for half the idle
		timeout, so the connection outlives a quiet spell (RFC 9000
		§10.1.2): for while something is in progress on it.
	**/
	public var keepAlive(default, set):Bool = false;

	@:noCompletion private function set_keepAlive(value:Bool):Bool {
		if (value != keepAlive) {
			keepAlive = value;
			if (value) {
				// So the owner asks for the timeout again.
				__wake();
			}
		}
		return value;
	}

	public final recovery:QuicRecovery;

	@:noCompletion private var __clientTls:Null<QuicTlsClientConfig> = null;
	/** Where packets go: the endpoint sets it, and a client that moves changes it. **/
	public var peerAddress(default, null):Null<String> = null;

	public var peerPort(default, null):Int = 0;

	/** Where the datagram `send` last wrote is to go. **/
	public var sendAddress(default, null):Null<String> = null;

	public var sendPort(default, null):Int = 0;

	/** Whether the peer has shown it receives at `peerAddress` since it moved there. **/
	public var pathValidated(default, null):Bool = true;

	/**
		Whether path MTU discovery may send datagrams larger than
		`config.maxDatagramSize`: only from a socket that refuses to fragment
		them, as the endpoint knows.
	**/
	public var pathMtuDiscovery:Bool = true;

	/** The largest datagram the path is known to carry, and the search for more. **/
	public final pathMtu:QuicPathMtu;

	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __issuer:Null<QuicCidIssuer> = null;

	/** The connection IDs this side has issued, the first being `localCid`; each routes here. **/
	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private final __issued:Array<IssuedCid> = [];

	@:noCompletion private var __nextCidSequence:Float = 1.0;
	@:noCompletion private final __newCidPending:Array<Float> = [];
	@:noCompletion private var __fromAddress:Null<String> = null;
	@:noCompletion private var __fromPort:Int = 0;
	@:noCompletion private var __datagramLength:Int = 0;
	@:noCompletion private var __packetDcid:Bytes = Bytes.alloc(0);
	@:noCompletion private var __pathChallenge:Null<Bytes> = null;
	@:noCompletion private var __pathChallengePending:Bool = false;
	@:noCompletion private var __pathDeadline:Float = 0.0;
	@:noCompletion private var __oldAddress:Null<String> = null;
	@:noCompletion private var __oldPort:Int = 0;
	@:noCompletion private var __pathReceived:Float = 0.0;
	@:noCompletion private var __pathSent:Float = 0.0;

	// The endpoint's own bookkeeping for this connection.
	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __timer:Int = -1;

	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __timerAt:Float = 0.0;

	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __onTimer:Null<Void->Void> = null;

	// The socket address `sendAddress` and `sendPort` resolved to, kept for the next datagram.
	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __target:Dynamic = null;

	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __targetAddress:Null<String> = null;

	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __targetPort:Int = 0;

	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private var __handshaking:Bool = false;

	@:noCompletion private var __initialDcid:Bytes;
	@:noCompletion private var __token:Bytes = Bytes.alloc(0);
	@:noCompletion private var __retrySourceCid:Null<Bytes> = null;
	@:noCompletion private var __retried:Bool = false;
	@:noCompletion private var __receivedAny:Bool = false;
	@:noCompletion private var __remoteCidLearned:Bool = false;
	@:noCompletion private var __resetToken:Bytes;
	@:noCompletion private final __peerResetTokens:Array<Bytes> = [];

	@:noCompletion private final __writeKey:Array<Null<QuicPacketKey>> = [null, null, null];
	@:noCompletion private final __readKey:Array<Null<QuicPacketKey>> = [null, null, null];
	@:noCompletion private final __writeHp:Array<Null<QuicHeaderProtection>> = [null, null, null];
	@:noCompletion private final __readHp:Array<Null<QuicHeaderProtection>> = [null, null, null];
	@:noCompletion private var __suite:QuicCipherSuite = AES_128_GCM_SHA256;
	@:noCompletion private var __writeSecret:Null<Bytes> = null;
	@:noCompletion private var __readSecret:Null<Bytes> = null;
	@:noCompletion private var __nextReadKey:Null<QuicPacketKey> = null;
	@:noCompletion private var __previousReadKey:Null<QuicPacketKey> = null;
	@:noCompletion private var __previousReadUntil:Float = 0.0;
	@:noCompletion private var __readPhase:Int = 0;
	@:noCompletion private var __firstPnInReadPhase:Float = 0.0;
	@:noCompletion private var __firstPnInWritePhase:Float = 0.0;
	@:noCompletion private var __keyUpdateAllowed:Bool = false;

	@:noCompletion private final __nextPn:Array<Float> = [0.0, 0.0, 0.0];
	@:noCompletion private final __received:Array<QuicRangeSet> = [
		new QuicRangeSet(MAX_ACK_RANGES),
		new QuicRangeSet(MAX_ACK_RANGES),
		new QuicRangeSet(MAX_ACK_RANGES)
	];
	@:noCompletion private final __receivedFloor:Array<Float> = [0.0, 0.0, 0.0];
	@:noCompletion private final __largestReceivedTime:Array<Float> = [0.0, 0.0, 0.0];
	@:noCompletion private final __ackPending:Array<Bool> = [false, false, false];
	@:noCompletion private final __elicitingSinceAck:Array<Int> = [0, 0, 0];
	@:noCompletion private var __ackDeadline:Float = 0.0;
	@:noCompletion private final __cryptoSend:Array<QuicSendBuffer> = [new QuicSendBuffer(), new QuicSendBuffer(), new QuicSendBuffer()];
	@:noCompletion private final __cryptoRecv:Array<QuicRecvBuffer> = [new QuicRecvBuffer(), new QuicRecvBuffer(), new QuicRecvBuffer()];
	@:noCompletion private final __probes:Array<Int> = [0, 0, 0];
	@:noCompletion private var __sentHandshakePacket:Bool = false;

	@:noCompletion private final __streams:Map<Int, QuicStream> = new Map();
	@:noCompletion private final __sendQueue:Array<QuicStream> = [];
	@:noCompletion private final __wentOut:Array<QuicStream> = [];
	@:noCompletion private var __localStreamCount:Array<Float> = [0.0, 0.0];
	@:noCompletion private var __peerStreamCount:Array<Float> = [0.0, 0.0];
	@:noCompletion private var __peerMaxStreams:Array<Float> = [0.0, 0.0];
	@:noCompletion private var __localMaxStreams:Array<Float> = [0.0, 0.0];
	@:noCompletion private var __peerStreamsClosed:Array<Float> = [0.0, 0.0];
	@:noCompletion private var __maxStreamsPending:Array<Bool> = [false, false];

	@:noCompletion private var __peerMaxData:Float = 0.0;
	@:noCompletion private var __dataSent:Float = 0.0;
	@:noCompletion private var __localMaxData:Float;
	@:noCompletion private var __dataReceived:Float = 0.0;
	@:noCompletion private var __dataConsumed:Float = 0.0;
	@:noCompletion private var __maxDataPending:Bool = false;
	@:noCompletion private var __handshakeDonePending:Bool = false;
	@:noCompletion private var __pingPending:Bool = false;
	@:noCompletion private final __pathResponses:Array<PathResponse> = [];
	@:noCompletion private final __peerCids:Array<PeerCid> = [];
	@:noCompletion private var __remoteCidSequence:Float = 0.0;
	@:noCompletion private final __retirePending:Array<Float> = [];
	@:noCompletion private final __datagramsOut:Array<Bytes> = [];

	@:noCompletion private var __bytesReceived:Float = 0.0;
	@:noCompletion private var __bytesSent:Float = 0.0;
	@:noCompletion private var __addressValidated:Bool = false;
	@:noCompletion private var __idleTimeout:Float = 0.0;
	@:noCompletion private var __idleDeadline:Float = 0.0;
	@:noCompletion private var __elicitingSentSinceReceive:Bool = false;
	@:noCompletion private var __pingAt:Float = 0.0;
	@:noCompletion private var __closeDeadline:Float = 0.0;
	// When the pacer lets the data that is waiting go, or 0.
	@:noCompletion private var __pacedUntil:Float = 0.0;
	// The spaces, as bits, whose data the window and the pacer let go now.
	@:noCompletion private var __open:Int = 0;
	// Whether the packet being built is a probe of the path's MTU.
	@:noCompletion private var __mtuProbing:Bool = false;
	// 1-RTT packets sent in a row that were only acknowledgements.
	@:noCompletion private var __ackOnlyInARow:Int = 0;
	// The next 1-RTT packet number to leave out.
	@:noCompletion private var __skipAt:Float = SKIP_MIN;
	@:noCompletion private var __closeFramePending:Bool = false;
	@:noCompletion private var __closedReported:Bool = false;
	@:noCompletion private var __now:Float = 0.0;
	@:noCompletion private var __peerAckDelayExponent:Int = 3;

	@:noCompletion private final __header:QuicPacketHeader = new QuicPacketHeader();
	@:noCompletion private final __frame:QuicFrame = new QuicFrame();
	@:noCompletion private final __reader:QuicReader = new QuicReader();
	@:noCompletion private final __writer:QuicWriter = new QuicWriter();
	@:noCompletion private final __chunk:QuicChunk = new QuicChunk();
	@:noCompletion private final __ackRanges:Array<Float> = [];

	@:noCompletion private function new(isServer:Bool, config:QuicConnectionConfig, version:Int, now:Float) {
		this.isServer = isServer;
		this.config = config;
		this.version = version;
		__now = now;
		recovery = new QuicRecovery(config.maxDatagramSize);
		pathMtu = new QuicPathMtu(config.maxDatagramSize);
		recovery.onAcked = __onPacketAcked;
		recovery.onLost = __onPacketLost;
		recovery.peerValidatedAddress = isServer;
		__localMaxData = config.initialMaxData;
		__localMaxStreams[0] = config.initialMaxStreamsBidi;
		__localMaxStreams[1] = config.initialMaxStreamsUni;
		__resetToken = __random(16);
		__idleTimeout = config.maxIdleTimeout / 1000;
		__idleDeadline = __idleTimeout > 0 ? now + __idleTimeout : 0.0;
	}

	/** A client connection, its ClientHello ready to `send`. **/
	public static function client(config:QuicConnectionConfig, tls:QuicTlsClientConfig, now:Float, ?localCid:Bytes):QuicConnection {
		var c:QuicConnection = new QuicConnection(false, config, config.versions[0], now);
		c.__clientTls = tls;
		c.__takeLocalCid(localCid);
		c.originalDcid = __random(8);
		c.__startClient();
		return c;
	}

	#if !(js && !nodejs)
	/**
		A server connection for a client's first Initial: `initialDcid` is the
		destination connection ID that Initial carried, `clientCid` its
		source. After a Retry the endpoint passes the client's original
		destination connection ID as `originalDcid` and validated the
		client's address with the token; otherwise `originalDcid` is null.
		Hand the Initial's datagram to `receive` next.
	**/
	public static function server(config:QuicConnectionConfig, tls:QuicTlsServerConfig, version:Int, initialDcid:Bytes, clientCid:Bytes,
			originalDcid:Null<Bytes>, now:Float, ?localCid:Bytes, ?resetToken:Bytes):QuicConnection {
		var c:QuicConnection = new QuicConnection(true, config, version, now);
		c.__takeLocalCid(localCid);
		if (resetToken != null) {
			c.__resetToken = resetToken;
		}
		c.remoteCid = clientCid;
		c.__remoteCidLearned = true;
		c.__initialDcid = initialDcid;
		if (originalDcid != null) {
			c.originalDcid = originalDcid;
			c.__retrySourceCid = initialDcid;
			c.__addressValidated = true;
		} else {
			c.originalDcid = initialDcid;
		}
		c.__installInitialKeys(initialDcid);
		var server:QuicTlsServer = new QuicTlsServer(tls.withTransportParameters(c.__localParameters().encode()));
		c.__attachTls(server);
		return c;
	}
	#end

	@:noCompletion private function __takeLocalCid(cid:Null<Bytes>):Void {
		localCid = cid == null ? __random(config.connectionIdLength) : cid;
		__issued.push({sequence: 0.0, cid: localCid, token: __resetToken});
	}

	@:noCompletion private function __startClient():Void {
		remoteCid = originalDcid;
		__initialDcid = originalDcid;
		__installInitialKeys(originalDcid);
		var client:QuicTlsClient = new QuicTlsClient(__clientTls.withTransportParameters(__localParameters().encode()));
		__attachTls(client);
		client.start();
		__pullTls();
	}

	@:noCompletion private function __localParameters():QuicTransportParameters {
		var p:QuicTransportParameters = new QuicTransportParameters();
		p.maxIdleTimeout = config.maxIdleTimeout;
		p.initialMaxData = config.initialMaxData;
		p.initialMaxStreamDataBidiLocal = config.initialMaxStreamDataBidiLocal;
		p.initialMaxStreamDataBidiRemote = config.initialMaxStreamDataBidiRemote;
		p.initialMaxStreamDataUni = config.initialMaxStreamDataUni;
		p.initialMaxStreamsBidi = config.initialMaxStreamsBidi;
		p.initialMaxStreamsUni = config.initialMaxStreamsUni;
		p.ackDelayExponent = config.ackDelayExponent;
		p.maxAckDelay = config.maxAckDelay;
		p.activeConnectionIdLimit = config.activeConnectionIdLimit;
		p.maxDatagramFrameSize = config.maxDatagramFrameSize;
		p.initialSourceConnectionId = localCid;
		if (isServer) {
			p.originalDestinationConnectionId = originalDcid;
			p.retrySourceConnectionId = __retrySourceCid;
			p.statelessResetToken = __resetToken;
		}
		return p;
	}

	@:noCompletion private function __installInitialKeys(dcid:Bytes):Void {
		var initial:Bytes = QuicKeyMaterial.initialSecret(version, dcid, 0, dcid.length);
		var clientSecret:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, false);
		var serverSecret:Bytes = QuicKeyMaterial.initialDirectionSecret(initial, true);
		var mine:Bytes = isServer ? serverSecret : clientSecret;
		var theirs:Bytes = isServer ? clientSecret : serverSecret;
		__writeKey[INITIAL] = QuicKeyMaterial.packetKey(AES_128_GCM_SHA256, version, mine);
		__writeHp[INITIAL] = QuicKeyMaterial.headerProtection(AES_128_GCM_SHA256, version, mine);
		__readKey[INITIAL] = QuicKeyMaterial.packetKey(AES_128_GCM_SHA256, version, theirs);
		__readHp[INITIAL] = QuicKeyMaterial.headerProtection(AES_128_GCM_SHA256, version, theirs);
	}

	@:noCompletion private function __attachTls(handshake:QuicTls):Void {
		tls = handshake;
		tls.onWriteSecret = (level, suite, secret) -> {
			var space:Int = __spaceOf(level);
			__suite = suite;
			__writeKey[space] = QuicKeyMaterial.packetKey(suite, version, secret);
			__writeHp[space] = QuicKeyMaterial.headerProtection(suite, version, secret);
			if (space == APPLICATION) {
				__writeSecret = secret;
			}
		};
		tls.onReadSecret = (level, suite, secret) -> {
			var space:Int = __spaceOf(level);
			__suite = suite;
			__readKey[space] = QuicKeyMaterial.packetKey(suite, version, secret);
			__readHp[space] = QuicKeyMaterial.headerProtection(suite, version, secret);
			if (space == APPLICATION) {
				__readSecret = secret;
				__nextReadKey = QuicKeyMaterial.packetKey(suite, version, QuicKeyMaterial.nextSecret(suite, version, secret));
			}
		};
	}

	@:noCompletion private static inline function __spaceOf(level:Int):Int {
		return level == QuicTls.INITIAL ? INITIAL : level == QuicTls.HANDSHAKE ? HANDSHAKE : APPLICATION;
	}

	@:noCompletion private static inline function __levelOf(space:Int):Int {
		return space == INITIAL ? QuicTls.INITIAL : space == HANDSHAKE ? QuicTls.HANDSHAKE : QuicTls.APPLICATION;
	}

	// ----------------------------------------------------------------- API

	/** Sets where packets go: the endpoint's, once it knows. **/
	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private function __setPeer(address:String, port:Int):Void {
		peerAddress = address;
		peerPort = port;
	}

	public var isClosed(get, never):Bool;

	private inline function get_isClosed():Bool {
		return state == CLOSED;
	}

	/**
		Opens a stream of this side's. Null when the peer's stream limit does
		not allow another yet (or before the peer's limits are known).
	**/
	public function openStream(bidirectional:Bool):Null<QuicStream> {
		if (state >= CLOSING) {
			return null;
		}
		var kind:Int = bidirectional ? 0 : 1;
		if (__localStreamCount[kind] >= __peerMaxStreams[kind]) {
			return null;
		}
		var index:Int = Std.int(__localStreamCount[kind]);
		__localStreamCount[kind]++;
		var id:Int = (index << 2) | (isServer ? 1 : 0) | (bidirectional ? 0 : 2);
		var p:QuicTransportParameters = peerParameters;
		var peerMax:Float = bidirectional ? p.initialMaxStreamDataBidiRemote : p.initialMaxStreamDataUni;
		var localMax:Float = bidirectional ? config.initialMaxStreamDataBidiLocal : 0.0;
		var stream:QuicStream = new QuicStream(this, id, true, peerMax, localMax);
		__streams.set(id, stream);
		return stream;
	}

	/**
		The largest DATAGRAM payload that fits a packet now: the datagram size
		in use, less a short header with the longest packet number, the AEAD
		tag, and the frame's type and length.
	**/
	public var maxDatagramPayload(get, never):Int;

	private inline function get_maxDatagramPayload():Int {
		return pathMtu.size - (1 + remoteCid.length + 4) - QuicAead.TAG_LENGTH - 3;
	}

	/** The stream with `id`, while it is open. **/
	public inline function stream(id:Int):Null<QuicStream> {
		return __streams.get(id);
	}

	/**
		Sends `data` as one unreliable DATAGRAM frame (RFC 9221). False when
		the peer accepts none that large, or one would not fit a packet.
	**/
	public function sendDatagram(data:Bytes):Bool {
		if (peerParameters == null || peerParameters.maxDatagramFrameSize < data.length + 3 || data.length > maxDatagramPayload
			|| state >= CLOSING) {
			return false;
		}
		__datagramsOut.push(data);
		__wake();
		return true;
	}

	/**
		Closes the connection with `errorCode`: the application's, or with
		`application` false the transport's. A CONNECTION_CLOSE goes out on the
		next `send`, and the connection waits three probe timeouts in the
		closing state before it is closed.
	**/
	public function close(errorCode:Float, reason:String = "", application:Bool = true):Void {
		__enterClosing(errorCode, reason, application);
		__wake();
	}

	/** Starts a 1-RTT key update (RFC 9001 §6). False while one cannot be started: before confirmation, or before the last one was acknowledged. **/
	public function initiateKeyUpdate():Bool {
		if (!handshakeConfirmed || !__keyUpdateAllowed || state != ESTABLISHED) {
			return false;
		}
		__rotateWriteKeys();
		return true;
	}

	/** When `onTimeout` is next due, or 0 for no timer at all. **/
	public function timeout():Float {
		if (state == CLOSED) {
			return 0.0;
		}
		if (state == CLOSING || state == DRAINING) {
			return __closeDeadline;
		}
		var t:Float = 0.0;
		inline function consider(at:Float) {
			if (at > 0 && (t == 0 || at < t)) {
				t = at;
			}
		}
		consider(recovery.lossDetectionTimer);
		consider(__idleDeadline);
		consider(__pacedUntil);
		if (keepAlive && handshakeComplete) {
			consider(__pingAt);
		}
		if (__elicitingSinceAck[APPLICATION] > 0) {
			consider(__ackDeadline);
		}
		if (!pathValidated) {
			consider(__pathDeadline);
		}
		return t;
	}

	public function onTimeout(now:Float):Void {
		__now = now;
		if (state == CLOSED) {
			return;
		}
		if (state == CLOSING || state == DRAINING) {
			if (now >= __closeDeadline) {
				__finishClose();
			}
			return;
		}
		if (__idleDeadline > 0 && now >= __idleDeadline) {
			// Silently: the peer's idle timer ends it the same way.
			closeCode = QuicTransportError.NO_ERROR;
			closeReason = "idle timeout";
			__finishClose();
			return;
		}
		if (keepAlive && handshakeComplete && __pingAt > 0 && now >= __pingAt) {
			__pingPending = true;
			__pingAt = now + __idleTimeout / 2;
		}
		if (!pathValidated && now >= __pathDeadline) {
			// The new address never answered: back to the old one.
			if (__oldAddress != null) {
				peerAddress = __oldAddress;
				peerPort = __oldPort;
			}
			pathValidated = true;
			__pathChallenge = null;
			__pathChallengePending = false;
		}
		if (now >= __pacedUntil) {
			__pacedUntil = 0.0;
		}
		if (__elicitingSinceAck[APPLICATION] > 0 && __ackDeadline > 0 && now >= __ackDeadline) {
			__ackPending[APPLICATION] = true;
		}
		if (recovery.lossDetectionTimer > 0 && now >= recovery.lossDetectionTimer) {
			var space:Int = recovery.onTimeout(now);
			__checkMtu(now);
			if (space >= 0) {
				__probe(space);
			}
		}
	}

	/**
		Whether datagrams of the size in use still get through: not when runs
		of them are lost while smaller ones arrive, nor when two probe
		timeouts in a row go unanswered. Then back to the base size, as a
		probe timeout's packets are built.
	**/
	@:noCompletion private function __checkMtu(now:Float):Void {
		if (pathMtu.size > pathMtu.base && (pathMtu.blackHole || recovery.ptoCount >= 2)) {
			pathMtu.onBlackHole(now);
			recovery.congestion.setMaxDatagramSize(pathMtu.size);
		}
	}

	/**
		Arms probes in `space` after a probe timeout: two packets, carrying
		again what is unacknowledged. In the handshake that is all of its
		CRYPTO data; after it, what the oldest packet in flight carried, so a
		lost last packet is made good by the probe and not a round trip after it.
	**/
	@:noCompletion private function __probe(space:Int):Void {
		if (__writeKey[space] == null || recovery.isDiscarded(space)) {
			// A client with nothing in flight: Handshake if it can, else Initial.
			space = __writeKey[HANDSHAKE] != null && !recovery.isDiscarded(HANDSHAKE) ? HANDSHAKE : INITIAL;
			if (__writeKey[space] == null || recovery.isDiscarded(space)) {
				return;
			}
		}
		__probes[space] = 2;
		var log:QuicSentLog = recovery.sent[space];
		for (i in 0...log.count) {
			var p:Null<QuicSentPacket> = log.at(i);
			if (p == null || !p.ackEliciting) {
				continue;
			}
			__requeue(p);
			if (space == APPLICATION) {
				break;
			}
		}
	}

	// ------------------------------------------------------------- receive

	/** A datagram from the peer: `length` bytes of `data` from `offset`. **/
	public function receive(data:Bytes, offset:Int, length:Int, now:Float, ?address:String, port:Int = 0):Void {
		__now = now;
		__fromAddress = address;
		__fromPort = port;
		__datagramLength = length;
		if (peerAddress == null && address != null) {
			peerAddress = address;
			peerPort = port;
		}
		if (!pathValidated && address == peerAddress && port == peerPort) {
			__pathReceived += length;
		}
		if (state == CLOSED || state == DRAINING) {
			return;
		}
		__bytesReceived += length;
		var at:Int = offset;
		var end:Int = offset + length;
		var any:Bool = false;
		while (at < end && state != CLOSED && state != DRAINING) {
			if (!__header.parse(data, at, end, localCid.length)) {
				break;
			}
			var next:Int = __header.end;
			var processed:Bool = __receivePacket(data, offset, length, now);
			any = any || processed;
			if (!processed && !__header.isLong && at == offset && __isStatelessReset(data, offset, length)) {
				closeReason = "stateless reset";
				closedByPeer = true;
				__enterDraining(now);
				return;
			}
			at = next;
		}
		if (any && state == CLOSING) {
			// Answer what still arrives with the close again.
			__closeFramePending = true;
		}
		__pullTls();
	}

	/**
		Whether a datagram is the peer's stateless reset (RFC 9000 §10.3): one
		this side could not route, since a reset's connection ID is random. If
		it is, the connection is over, and waits out its draining period.
	**/
	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private function __takeStatelessReset(data:Bytes, offset:Int, length:Int, now:Float):Bool {
		if (state >= DRAINING || !__isStatelessReset(data, offset, length)) {
			return false;
		}
		closeReason = "stateless reset";
		closedByPeer = true;
		__enterDraining(now);
		return true;
	}

	@:noCompletion private function __isStatelessReset(data:Bytes, offset:Int, length:Int):Bool {
		if (length < 21) {
			return false;
		}
		for (token in __peerResetTokens) {
			var difference:Int = 0;
			for (i in 0...16) {
				difference |= token.get(i) ^ data.get(offset + length - 16 + i);
			}
			if (difference == 0) {
				return true;
			}
		}
		return false;
	}

	@:noCompletion private function __addressedHere(data:Bytes):Bool {
		var h:QuicPacketHeader = __header;
		for (c in __issued) {
			if (h.dcidEquals(data, c.cid, 0, c.cid.length)) {
				return true;
			}
		}
		return isServer && h.dcidEquals(data, __initialDcid, 0, __initialDcid.length);
	}

	/** One packet; true when it was decrypted and taken. **/
	@:noCompletion private function __receivePacket(data:Bytes, datagramOffset:Int, datagramLength:Int, now:Float):Bool {
		var h:QuicPacketHeader = __header;
		switch (h.type) {
			case VERSION_NEGOTIATION:
				if (!isServer) {
					__versionNegotiation(data);
				}
				return false;
			case RETRY:
				if (!isServer) {
					__retry(data, datagramOffset + datagramLength);
				}
				return false;
			case UNSUPPORTED_VERSION | ZERO_RTT:
				return false;
			default:
		}
		if (h.isLong && h.version != version) {
			return false;
		}
		if (!__addressedHere(data)) {
			return false;
		}
		var space:Int = h.type.space;
		var key:Null<QuicPacketKey> = __readKey[space];
		var hp:Null<QuicHeaderProtection> = __readHp[space];
		if (key == null || hp == null) {
			return false;
		}
		var pnLength:Int = hp.remove(data, h.start, h.pnOffset, h.end);
		if (pnLength == 0) {
			return false;
		}
		var largest:Float = __received[space].isEmpty() ? QuicPacketNumber.NONE : __received[space].max() - 1;
		var pn:Float = QuicPacketNumber.decode(QuicPacketNumber.readTruncated(data, h.pnOffset, pnLength), pnLength, largest);
		var payload:Int = h.pnOffset + pnLength;
		var first:Int = data.get(h.start);

		var phaseChange:Bool = false;
		if (space == APPLICATION) {
			var phase:Int = (first & 0x04) != 0 ? 1 : 0;
			if (phase != __readPhase) {
				if (__previousReadKey != null && pn < __firstPnInReadPhase) {
					key = __previousReadKey;
				} else if (__nextReadKey != null && handshakeConfirmed) {
					key = __nextReadKey;
					phaseChange = true;
				} else {
					return false;
				}
			}
		}
		if (!key.open(data, h.start, payload, h.end - payload, pn)) {
			return false;
		}
		if ((h.isLong && (first & 0x0c) != 0) || (!h.isLong && (first & 0x18) != 0)) {
			__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "reserved bits set");
			return true;
		}
		if (phaseChange) {
			__rotateReadKeys(pn, now);
		}
		if (pn < __receivedFloor[space] || __received[space].contains(pn)) {
			return true;
		}
		__receivedAny = true;
		if (!isServer && !__remoteCidLearned && h.isLong) {
			// The server's own connection ID, from its first Initial on.
			remoteCid = data.sub(h.scidOffset, h.scidLength);
			__remoteCidLearned = true;
		}
		if (isServer && space == HANDSHAKE) {
			__addressValidated = true;
			recovery.amplificationBlocked = false;
			__discardSpace(INITIAL, now);
		}

		var r:QuicReader = __reader;
		var payloadEnd:Int = h.end - QuicAead.TAG_LENGTH;
		r.reset(data, payload, payloadEnd);
		if (r.remaining == 0) {
			__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "a packet with no frames");
			return true;
		}
		__packetDcid = data.sub(h.dcidOffset, h.dcidLength);
		var eliciting:Bool = false;
		// Whether anything but path probing was in it (RFC 9000 §9.1).
		var nonProbing:Bool = false;
		var f:QuicFrame = __frame;
		while (r.remaining > 0 && state != DRAINING && state != CLOSED) {
			var error:Int = QuicFrameReader.read(r, f);
			if (error != 0) {
				__closeWith(error, "a malformed frame");
				return true;
			}
			if (!QuicFrameType.allowedIn(f.type, h.type, f.application)) {
				__closeWith(QuicTransportError.PROTOCOL_VIOLATION, 'frame ${f.type} where it may not be');
				return true;
			}
			if (QuicFrameType.isAckEliciting(f.type)) {
				eliciting = true;
			}
			if (f.type != QuicFrameType.PADDING && f.type != QuicFrameType.PATH_CHALLENGE && f.type != QuicFrameType.PATH_RESPONSE
				&& f.type != QuicFrameType.NEW_CONNECTION_ID) {
				nonProbing = true;
			}
			if (state == CLOSING && f.type != QuicFrameType.CONNECTION_CLOSE) {
				continue;
			}
			__handleFrame(space, f, now);
		}

		var wasLargest:Bool = largest < 0 || pn > largest;
		if (isServer && space == APPLICATION && nonProbing && wasLargest && __fromAddress != null
			&& (__fromAddress != peerAddress || __fromPort != peerPort) && state < CLOSING) {
			__migrate(now);
		}
		__received[space].add(pn, pn + 1);
		if (__received[space].droppedBelow > __receivedFloor[space]) {
			// Ranges dropped for room count as processed: anything below what
			// is kept is a duplicate now, as it must be (RFC 9000 §12.3).
			__receivedFloor[space] = __received[space].droppedBelow;
		}
		if (wasLargest) {
			__largestReceivedTime[space] = now;
		}
		if (eliciting) {
			__elicitingSinceAck[space]++;
			if (space != APPLICATION || !wasLargest || pn != largest + 1 || __elicitingSinceAck[space] >= 2) {
				__ackPending[space] = true;
			} else if (__ackDeadline == 0 || __ackDeadline < now) {
				__ackDeadline = now + config.maxAckDelay / 1000;
			}
		}
		if (__idleTimeout > 0 && state < CLOSING) {
			__idleDeadline = now + Math.max(__idleTimeout, 3 * recovery.ptoDuration());
			__elicitingSentSinceReceive = false;
			__pingAt = now + __idleTimeout / 2;
		}
		return true;
	}

	@:noCompletion private function __handleFrame(space:Int, f:QuicFrame, now:Float):Void {
		switch (f.type) {
			case QuicFrameType.PADDING | QuicFrameType.PING:
			case QuicFrameType.ACK:
				var exponent:Int = space == APPLICATION ? __peerAckDelayExponent : 3;
				var delay:Float = f.ackDelay * Math.pow(2, exponent) / 1000000;
				if (!recovery.onAckReceived(space, f, delay, __nextPn[space], now)) {
					__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "an ACK of a packet never sent");
				}
				__checkMtu(now);
				if (!isServer && space == HANDSHAKE) {
					recovery.peerValidatedAddress = true;
				}
			case QuicFrameType.CRYPTO:
				__crypto(space, f);
			case QuicFrameType.STREAM:
				__streamFrame(f);
			case QuicFrameType.RESET_STREAM:
				__resetStreamFrame(f);
			case QuicFrameType.STOP_SENDING:
				var s:Null<QuicStream> = __streamFor(f.streamId, true);
				if (s != null) {
					s.__peerStop(f.errorCode);
				}
			case QuicFrameType.MAX_DATA:
				if (f.maximum > __peerMaxData) {
					__peerMaxData = f.maximum;
				}
			case QuicFrameType.MAX_STREAM_DATA:
				var s:Null<QuicStream> = __streamFor(f.streamId, true);
				if (s != null && f.maximum > s.__peerMaxData) {
					s.__peerMaxData = f.maximum;
					__enqueue(s);
				}
			case QuicFrameType.MAX_STREAMS:
				var kind:Int = f.bidirectional ? 0 : 1;
				if (f.maximum > __peerMaxStreams[kind]) {
					__peerMaxStreams[kind] = f.maximum;
					if (onStreamsAllowed != null) {
						onStreamsAllowed();
					}
				}
			case QuicFrameType.DATA_BLOCKED | QuicFrameType.STREAM_DATA_BLOCKED | QuicFrameType.STREAMS_BLOCKED:
			case QuicFrameType.NEW_TOKEN:
				if (isServer) {
					__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "a client sent NEW_TOKEN");
				}
			case QuicFrameType.NEW_CONNECTION_ID:
				__newConnectionId(f);
			case QuicFrameType.RETIRE_CONNECTION_ID:
				__retireIssued(f.sequence);
			case QuicFrameType.PATH_CHALLENGE:
				// Answered to where it came from, which may not be the path in use.
				if (__pathResponses.length < 8) {
					__pathResponses.push({
						data: __reader.bytes.sub(f.dataOffset, 8),
						address: __fromAddress,
						port: __fromPort,
						received: __datagramLength
					});
				}
			case QuicFrameType.PATH_RESPONSE:
				if (__pathChallenge != null && __reader.bytes.sub(f.dataOffset, 8).compare(__pathChallenge) == 0) {
					__pathChallenge = null;
					__pathChallengePending = false;
					pathValidated = true;
					__oldAddress = null;
				}
			case QuicFrameType.CONNECTION_CLOSE:
				closeCode = f.errorCode;
				closeApplication = f.application;
				// Meant to be UTF-8, and not always: a malformed sequence reads as U+FFFD.
				closeReason = crossbyte._internal.Utf8.lenientOf(__reader.bytes, f.dataOffset, f.dataLength);
				closedByPeer = true;
				__enterDraining(now);
			case QuicFrameType.HANDSHAKE_DONE:
				if (isServer) {
					__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "a client sent HANDSHAKE_DONE");
				} else {
					__confirm(now);
				}
			case QuicFrameType.DATAGRAM:
				if (config.maxDatagramFrameSize < 0 || f.dataLength > config.maxDatagramFrameSize) {
					__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "a DATAGRAM frame not accepted");
				} else if (onDatagram != null) {
					onDatagram(__reader.bytes.sub(f.dataOffset, f.dataLength));
				}
			default:
		}
	}

	@:noCompletion private function __crypto(space:Int, f:QuicFrame):Void {
		var buffer:QuicRecvBuffer = __cryptoRecv[space];
		if (f.offset + f.dataLength - buffer.readOffset > MAX_CRYPTO_BUFFER) {
			__closeWith(QuicTransportError.CRYPTO_BUFFER_EXCEEDED, "too much CRYPTO data out of order");
			return;
		}
		buffer.insert(f.offset, __reader.bytes, f.dataOffset, f.dataLength);
		var ready:Int = buffer.readable;
		if (ready > 0) {
			var bytes:Bytes = Bytes.alloc(ready);
			buffer.read(bytes, 0, ready);
			tls.receive(__levelOf(space), bytes, 0, ready);
			__pullTls();
		}
	}

	/** Takes what TLS produced: messages to send, failure, completion, the peer's parameters. **/
	@:noCompletion private function __pullTls():Void {
		if (tls == null || state >= CLOSING) {
			return;
		}
		for (space in 0...3) {
			var out:Null<Bytes> = tls.takeOutput(__levelOf(space));
			if (out != null) {
				__cryptoSend[space].write(out, 0, out.length);
			}
		}
		if (tls.error != null) {
			__closeWith(tls.error.code, tls.error.reason);
			return;
		}
		if (peerParameters == null && tls.peerTransportParameters != null) {
			if (!__takePeerParameters(tls.peerTransportParameters)) {
				return;
			}
		}
		if (tls.complete && !handshakeComplete) {
			handshakeComplete = true;
			state = ESTABLISHED;
			if (isServer) {
				__handshakeDonePending = true;
				__confirm(__now);
			}
			if (onHandshake != null) {
				onHandshake();
			}
		}
	}

	@:noCompletion private function __takePeerParameters(p:QuicTransportParameters):Bool {
		// RFC 9000 §7.3: the connection IDs each side used, authenticated.
		if (!__same(p.initialSourceConnectionId, remoteCid)) {
			__closeWith(QuicTransportError.TRANSPORT_PARAMETER_ERROR, "initial_source_connection_id does not match");
			return false;
		}
		if (!isServer) {
			if (!__same(p.originalDestinationConnectionId, originalDcid)) {
				__closeWith(QuicTransportError.TRANSPORT_PARAMETER_ERROR, "original_destination_connection_id does not match");
				return false;
			}
			if (!__same(p.retrySourceConnectionId, __retrySourceCid)) {
				__closeWith(QuicTransportError.TRANSPORT_PARAMETER_ERROR, "retry_source_connection_id does not match");
				return false;
			}
			if (p.statelessResetToken != null) {
				__peerResetTokens.push(p.statelessResetToken);
			}
		}
		peerParameters = p;
		__peerMaxData = p.initialMaxData;
		__peerMaxStreams[0] = p.initialMaxStreamsBidi;
		__peerMaxStreams[1] = p.initialMaxStreamsUni;
		__peerAckDelayExponent = p.ackDelayExponent;
		recovery.maxAckDelay = p.maxAckDelay / 1000;
		if (p.maxIdleTimeout > 0 && (config.maxIdleTimeout <= 0 || p.maxIdleTimeout < config.maxIdleTimeout)) {
			__idleTimeout = p.maxIdleTimeout / 1000;
		}
		return true;
	}

	@:noCompletion private static function __same(a:Null<Bytes>, b:Null<Bytes>):Bool {
		if (a == null || b == null) {
			return a == null && b == null;
		}
		return a.compare(b) == 0;
	}

	@:noCompletion private function __confirm(now:Float):Void {
		if (handshakeConfirmed) {
			return;
		}
		handshakeConfirmed = true;
		recovery.handshakeConfirmed = true;
		recovery.peerValidatedAddress = true;
		__keyUpdateAllowed = true;
		__discardSpace(INITIAL, now);
		__discardSpace(HANDSHAKE, now);
		__issueCids();
	}

	/** Issues connection IDs until the peer holds as many as it takes, so it can move to one nobody has linked to this path. **/
	@:noCompletion private function __issueCids():Void {
		if (__issuer == null || peerParameters == null) {
			return;
		}
		var limit:Float = peerParameters.activeConnectionIdLimit < 4 ? peerParameters.activeConnectionIdLimit : 4;
		while (__issued.length < limit) {
			var made = __issuer.issueCid(this);
			var sequence:Float = __nextCidSequence++;
			__issued.push({sequence: sequence, cid: made.cid, token: made.token});
			__newCidPending.push(sequence);
		}
	}

	@:noCompletion private function __retireIssued(sequence:Float):Void {
		if (sequence >= __nextCidSequence) {
			__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "a connection ID retired that was never issued");
			return;
		}
		for (c in __issued) {
			if (c.sequence == sequence) {
				if (c.cid.compare(__packetDcid) == 0) {
					__closeWith(QuicTransportError.PROTOCOL_VIOLATION, "a connection ID retired by a packet sent to it");
					return;
				}
				__issued.remove(c);
				if (__issuer != null) {
					__issuer.retireCid(this, c.cid);
				}
				__issueCids();
				return;
			}
		}
	}

	/** The client now sends from another address: follow it there, as far as RFC 9000 §9.3 lets a server before it shows it receives there. **/
	@:noCompletion private function __migrate(now:Float):Void {
		var sameHost:Bool = __fromAddress == peerAddress;
		if (pathValidated) {
			__oldAddress = peerAddress;
			__oldPort = peerPort;
		}
		peerAddress = __fromAddress;
		peerPort = __fromPort;
		pathValidated = false;
		__pathReceived = __datagramLength;
		__pathSent = 0.0;
		__pathChallenge = __random(8);
		__pathChallengePending = true;
		__pathDeadline = now + 3 * recovery.ptoDuration();
		if (!sameHost) {
			// Another host: what this one knew of the path says nothing of that one.
			pathMtu.reset();
			recovery.congestion.setMaxDatagramSize(pathMtu.size);
			recovery.resetPath();
		}
	}

	@:noCompletion private function __discardSpace(space:Int, now:Float):Void {
		if (recovery.isDiscarded(space)) {
			return;
		}
		recovery.discardSpace(space, now);
		__writeKey[space] = null;
		__readKey[space] = null;
		__ackPending[space] = false;
		__elicitingSinceAck[space] = 0;
		__probes[space] = 0;
	}

	@:noCompletion private function __versionNegotiation(data:Bytes):Void {
		// Only before anything else has come back, and never one that lists
		// the version in use (RFC 9000 §6.2).
		if (__receivedAny || __retried) {
			return;
		}
		var h:QuicPacketHeader = __header;
		if (!h.dcidEquals(data, localCid, 0, localCid.length)) {
			return;
		}
		var offered:Array<Int> = [];
		for (i in 0...h.versionsCount) {
			offered.push(__be32(data, h.versionsOffset + i * 4));
		}
		if (offered.indexOf(version) >= 0) {
			return;
		}
		for (v in config.versions) {
			if (offered.indexOf(v) >= 0) {
				__restart(v);
				return;
			}
		}
		closeCode = QuicTransportError.VERSION_NEGOTIATION_ERROR;
		closeReason = "no version in common";
		__finishClose();
	}

	@:noCompletion private static inline function __be32(b:Bytes, at:Int):Int {
		return (b.get(at) << 24) | (b.get(at + 1) << 16) | (b.get(at + 2) << 8) | b.get(at + 3);
	}

	/** Starts again with `version`, as a client whose first version the server does not speak. **/
	@:noCompletion private function __restart(newVersion:Int):Void {
		version = newVersion;
		for (s in 0...3) {
			recovery.forget(s, __now);
			__writeKey[s] = null;
			__readKey[s] = null;
			__writeHp[s] = null;
			__readHp[s] = null;
			__cryptoSend[s] = new QuicSendBuffer();
			__cryptoRecv[s] = new QuicRecvBuffer();
		}
		__startClient();
	}

	@:noCompletion private function __retry(data:Bytes, end:Int):Void {
		var h:QuicPacketHeader = __header;
		// One Retry, before anything else from the server, answering this
		// client's own Initial (RFC 9000 §17.2.5.2).
		if (__retried || __receivedAny || h.tokenLength == 0) {
			return;
		}
		if (!h.dcidEquals(data, localCid, 0, localCid.length)) {
			return;
		}
		if (!QuicRetry.verify(version, originalDcid, 0, originalDcid.length, data, h.start, end)) {
			return;
		}
		__retried = true;
		__token = data.sub(h.tokenOffset, h.tokenLength);
		__retrySourceCid = data.sub(h.scidOffset, h.scidLength);
		remoteCid = __retrySourceCid;
		__installInitialKeys(remoteCid);
		// The ClientHello goes again, whole, under the new keys.
		var hello:QuicSendBuffer = __cryptoSend[INITIAL];
		hello.onLost(0, Std.int(hello.sentOffset), false);
		recovery.forget(INITIAL, __now);
	}

	/**
		Moves to the next connection ID the peer gave, and gives back the one
		in use: what a client does when it moves, so that nobody watching can
		link the old address to the new (RFC 9000 §9.5). False with none spare.
	**/
	@:allow(crossbyte._internal.quic.QuicEndpoint)
	@:noCompletion private function __useNextCid():Bool {
		var best:Null<PeerCid> = null;
		for (c in __peerCids) {
			if (best == null || c.sequence < best.sequence) {
				best = c;
			}
		}
		if (best == null) {
			return false;
		}
		__peerCids.remove(best);
		__retirePending.push(__remoteCidSequence);
		remoteCid = best.cid;
		__remoteCidSequence = best.sequence;
		return true;
	}

	@:noCompletion private function __newConnectionId(f:QuicFrame):Void {
		var bytes:Bytes = __reader.bytes;
		for (c in __peerCids) {
			if (c.sequence == f.sequence) {
				return;
			}
		}
		if (f.sequence < __remoteCidSequence) {
			__retirePending.push(f.sequence);
			return;
		}
		__peerCids.push({sequence: f.sequence, cid: bytes.sub(f.cidOffset, f.cidLength), token: bytes.sub(f.resetTokenOffset, 16)});
		__peerResetTokens.push(bytes.sub(f.resetTokenOffset, 16));
		if (__peerCids.length + 1 > config.activeConnectionIdLimit) {
			__closeWith(QuicTransportError.CONNECTION_ID_LIMIT_ERROR, "more connection IDs than the limit");
			return;
		}
		if (f.retirePriorTo > __remoteCidSequence) {
			// Move to the lowest connection ID not retired, and retire the rest.
			__retirePending.push(__remoteCidSequence);
			var best:Null<PeerCid> = null;
			for (c in __peerCids.copy()) {
				if (c.sequence < f.retirePriorTo) {
					__retirePending.push(c.sequence);
					__peerCids.remove(c);
				} else if (best == null || c.sequence < best.sequence) {
					best = c;
				}
			}
			if (best != null) {
				__peerCids.remove(best);
				remoteCid = best.cid;
				__remoteCidSequence = best.sequence;
			}
		}
	}

	// ------------------------------------------------------------- streams

	/**
		The stream a frame names, opening the peer's up to it. `sending` says
		the frame is about this side's sending half. Null when the frame is to
		be ignored (a stream already closed) or the connection closed over it.
	**/
	@:noCompletion private function __streamFor(streamId:Float, sending:Bool):Null<QuicStream> {
		if (streamId > 0x7fffffff) {
			__closeWith(QuicTransportError.STREAM_LIMIT_ERROR, "a stream ID past every limit");
			return null;
		}
		var id:Int = Std.int(streamId);
		var local:Bool = (id & 1) == (isServer ? 1 : 0);
		var bidirectional:Bool = (id & 2) == 0;
		var kind:Int = bidirectional ? 0 : 1;
		var index:Float = (id >>> 2) * 1.0;
		if (!bidirectional && (local != sending)) {
			// Writing to the peer's unidirectional stream, or reading from ours.
			__closeWith(QuicTransportError.STREAM_STATE_ERROR, 'stream $id does not run that way');
			return null;
		}
		var existing:Null<QuicStream> = __streams.get(id);
		if (existing != null) {
			return existing;
		}
		if (local) {
			if (index >= __localStreamCount[kind]) {
				__closeWith(QuicTransportError.STREAM_STATE_ERROR, 'stream $id was never opened');
			}
			return null;
		}
		if (index >= __localMaxStreams[kind]) {
			__closeWith(QuicTransportError.STREAM_LIMIT_ERROR, 'stream $id is past the limit');
			return null;
		}
		if (index < __peerStreamCount[kind]) {
			// Opened and closed already.
			return null;
		}
		var opened:QuicStream = null;
		while (__peerStreamCount[kind] <= index) {
			var n:Int = Std.int(__peerStreamCount[kind]);
			__peerStreamCount[kind]++;
			var newId:Int = (n << 2) | (isServer ? 0 : 1) | (bidirectional ? 0 : 2);
			var p:QuicTransportParameters = peerParameters;
			var peerMax:Float = bidirectional ? (p == null ? 0.0 : p.initialMaxStreamDataBidiLocal) : 0.0;
			var localMax:Float = bidirectional ? config.initialMaxStreamDataBidiRemote : config.initialMaxStreamDataUni;
			var s:QuicStream = new QuicStream(this, newId, false, peerMax, localMax);
			__streams.set(newId, s);
			if (onStream != null) {
				onStream(s);
			}
			opened = s;
		}
		return __streams.get(id);
	}

	@:noCompletion private function __streamFrame(f:QuicFrame):Void {
		var s:Null<QuicStream> = __streamFor(f.streamId, false);
		if (s == null || s.resetByPeer >= 0) {
			return;
		}
		var end:Float = f.offset + f.dataLength;
		var recv:QuicRecvBuffer = s.__recv;
		var endKnown:Bool = recv.finalSize >= 0;
		var readableBefore:Int = recv.readable;
		if (end > s.__localMaxData) {
			__closeWith(QuicTransportError.FLOW_CONTROL_ERROR, 'stream ${s.id} past its limit');
			return;
		}
		if ((recv.finalSize >= 0 && end > recv.finalSize) || (f.fin && !recv.setFinalSize(end))) {
			__closeWith(QuicTransportError.FINAL_SIZE_ERROR, 'stream ${s.id} past its end');
			return;
		}
		if (end > recv.highestOffset) {
			__dataReceived += end - recv.highestOffset;
			if (__dataReceived > __localMaxData) {
				__closeWith(QuicTransportError.FLOW_CONTROL_ERROR, "the connection past its limit");
				return;
			}
		}
		var highestBefore:Float = recv.highestOffset;
		recv.insert(f.offset, __reader.bytes, f.dataOffset, f.dataLength);
		if (recv.discarding) {
			// Asked to stop, and what it had sent still arrives: not read, but
			// counted, or the two sides would disagree about the window.
			__consumed(recv.highestOffset - highestBefore);
			__checkClosed(s);
			return;
		}
		// Only for something new: a repeat of what has arrived says nothing.
		if ((recv.readable > readableBefore || (!endKnown && recv.finalSize >= 0)) && s.onReadable != null) {
			s.onReadable(s);
		}
		__checkClosed(s);
	}

	@:noCompletion private function __resetStreamFrame(f:QuicFrame):Void {
		var s:Null<QuicStream> = __streamFor(f.streamId, false);
		if (s == null || s.resetByPeer >= 0) {
			return;
		}
		var recv:QuicRecvBuffer = s.__recv;
		if (f.finalSize < recv.highestOffset || (recv.finalSize >= 0 && recv.finalSize != f.finalSize)) {
			__closeWith(QuicTransportError.FINAL_SIZE_ERROR, 'stream ${s.id} reset at another size');
			return;
		}
		if (f.finalSize > s.__localMaxData) {
			__closeWith(QuicTransportError.FLOW_CONTROL_ERROR, 'stream ${s.id} reset past its limit');
			return;
		}
		__dataReceived += f.finalSize - recv.highestOffset;
		// What was never read is given back to the connection's window.
		__consumed(f.finalSize - recv.readOffset);
		recv.setFinalSize(f.finalSize);
		s.__peerReset(f.errorCode);
		if (s.onReadable != null) {
			s.onReadable(s);
		}
		__checkClosed(s);
	}

	@:allow(crossbyte._internal.quic.QuicStream)
	@:noCompletion private function __streamWritten(s:QuicStream):Void {
		__enqueue(s);
		__wake();
	}

	@:noCompletion private inline function __wake():Void {
		if (onWake != null) {
			onWake();
		}
	}

	@:allow(crossbyte._internal.quic.QuicStream)
	@:noCompletion private function __streamRead(s:QuicStream, n:Int):Void {
		__consumed(n);
		var recv:QuicRecvBuffer = s.__recv;
		if (recv.finalSize < 0 && s.__localMaxData - recv.readOffset < s.__window / 2) {
			s.__localMaxData = recv.readOffset + s.__window;
			s.__maxStreamDataPending = true;
			__enqueue(s);
		}
		__checkClosed(s);
		if (__maxDataPending || s.__maxStreamDataPending) {
			__wake();
		}
	}

	/** Gives `n` bytes back to the connection's window: read, or never to be. **/
	@:noCompletion private function __consumed(n:Float):Void {
		__dataConsumed += n;
		if (__localMaxData - __dataConsumed < config.initialMaxData / 2) {
			__localMaxData = __dataConsumed + config.initialMaxData;
			__maxDataPending = true;
		}
	}

	/** What a stream holds unread, and all that arrives on it, will not be read. **/
	@:allow(crossbyte._internal.quic.QuicStream)
	@:noCompletion private function __streamDiscarded(s:QuicStream):Void {
		var recv:QuicRecvBuffer = s.__recv;
		__consumed(recv.highestOffset - recv.readOffset);
		recv.discard();
		__checkClosed(s);
	}

	/**
		Calls `onWritable` of each stream some of whose data has gone out
		since this was last called. For the endpoint, after a send.

		@return Whether any was called, and so may have more to send.
	**/
	@:allow(crossbyte._internal.quic)
	@:noCompletion private function __notifyWritable():Bool {
		if (__wentOut.length == 0) {
			return false;
		}
		var list:Array<QuicStream> = __wentOut.copy();
		__wentOut.resize(0);
		for (s in list) {
			s.__wentOut = false;
			if (s.onWritable != null && state < CLOSING && s.__resetCode < 0) {
				s.onWritable(s);
			}
		}
		return true;
	}

	@:noCompletion private function __enqueue(s:QuicStream):Void {
		if (__sendQueue.indexOf(s) < 0) {
			__sendQueue.push(s);
		}
	}

	/** Lets a stream's state go once both halves are done, and gives the peer another stream for each of its own that closes. **/
	@:noCompletion private function __checkClosed(s:QuicStream):Void {
		if (s.__closedCounted || !s.__isClosed()) {
			return;
		}
		s.__closedCounted = true;
		__streams.remove(s.id);
		__sendQueue.remove(s);
		var local:Bool = (s.id & 1) == (isServer ? 1 : 0);
		if (!local) {
			var kind:Int = s.isBidirectional ? 0 : 1;
			__peerStreamsClosed[kind]++;
			var limit:Float = __peerStreamsClosed[kind] + (kind == 0 ? config.initialMaxStreamsBidi : config.initialMaxStreamsUni);
			if (limit > __localMaxStreams[kind]) {
				__localMaxStreams[kind] = limit;
				__maxStreamsPending[kind] = true;
			}
		}
	}

	// ------------------------------------------------------------ settling

	@:noCompletion private function __onPacketAcked(space:Int, p:QuicSentPacket):Void {
		if (space == APPLICATION) {
			if (p.mtuProbe) {
				pathMtu.onProbeAcked(p.size, __now);
				recovery.congestion.setMaxDatagramSize(pathMtu.size);
			} else {
				pathMtu.onAcked(p.packetNumber, p.size);
			}
		}
		if (p.largestAcknowledged >= 0 && p.largestAcknowledged + 1 > __receivedFloor[space]) {
			// The peer has our ACK up to there: no need to report those again.
			__receivedFloor[space] = p.largestAcknowledged + 1;
			__received[space].removeBelow(__receivedFloor[space] - 1);
		}
		if (space == APPLICATION && p.packetNumber >= __firstPnInWritePhase) {
			__keyUpdateAllowed = handshakeConfirmed;
		}
		for (i in 0...p.frameCount) {
			var f:QuicSentFrame = p.frames[i];
			switch (f.kind) {
				case QuicSentFrame.CRYPTO:
					__cryptoSend[Std.int(f.id)].onAcked(f.offset, f.length, false);
				case QuicSentFrame.STREAM:
					var s:Null<QuicStream> = __streams.get(Std.int(f.id));
					if (s != null) {
						s.__send.onAcked(f.offset, f.length, f.fin);
						if (s.__send.allAcked && !s.__completeReported) {
							s.__completeReported = true;
							if (s.onComplete != null) {
								s.onComplete(s);
							}
						}
						__checkClosed(s);
					}
				case QuicSentFrame.RESET_STREAM:
					var s:Null<QuicStream> = __streams.get(Std.int(f.id));
					if (s != null) {
						s.__resetAcked = true;
						__checkClosed(s);
					}
				default:
			}
		}
	}

	@:noCompletion private function __onPacketLost(space:Int, p:QuicSentPacket):Void {
		if (space == APPLICATION) {
			if (p.mtuProbe) {
				pathMtu.onProbeLost(p.size, __now);
			} else {
				pathMtu.onLost(p.packetNumber, p.size);
			}
		}
		__requeue(p);
	}

	/** Queues again what `p` carried, to go in another packet. **/
	@:noCompletion private function __requeue(p:QuicSentPacket):Void {
		for (i in 0...p.frameCount) {
			var f:QuicSentFrame = p.frames[i];
			switch (f.kind) {
				case QuicSentFrame.CRYPTO:
					__cryptoSend[Std.int(f.id)].onLost(f.offset, f.length, false);
				case QuicSentFrame.STREAM:
					var s:Null<QuicStream> = __streams.get(Std.int(f.id));
					if (s != null && s.__resetCode < 0) {
						s.__send.onLost(f.offset, f.length, f.fin);
						__enqueue(s);
					}
				case QuicSentFrame.MAX_DATA:
					__maxDataPending = true;
				case QuicSentFrame.MAX_STREAM_DATA:
					var s:Null<QuicStream> = __streams.get(Std.int(f.id));
					if (s != null && s.__recv.finalSize < 0) {
						s.__maxStreamDataPending = true;
						__enqueue(s);
					}
				case QuicSentFrame.MAX_STREAMS_BIDI:
					__maxStreamsPending[0] = true;
				case QuicSentFrame.MAX_STREAMS_UNI:
					__maxStreamsPending[1] = true;
				case QuicSentFrame.RESET_STREAM:
					var s:Null<QuicStream> = __streams.get(Std.int(f.id));
					if (s != null) {
						s.__resetPending = true;
						__enqueue(s);
					}
				case QuicSentFrame.STOP_SENDING:
					var s:Null<QuicStream> = __streams.get(Std.int(f.id));
					if (s != null) {
						s.__stopPending = true;
						__enqueue(s);
					}
				case QuicSentFrame.HANDSHAKE_DONE:
					__handshakeDonePending = true;
				case QuicSentFrame.RETIRE_CONNECTION_ID:
					__retirePending.push(f.id);
				case QuicSentFrame.NEW_CONNECTION_ID:
					__newCidPending.push(f.id);
				case QuicSentFrame.PATH_CHALLENGE:
					if (!pathValidated && __pathChallenge != null) {
						__pathChallengePending = true;
					}
				default:
			}
		}
	}

	// ---------------------------------------------------------------- send

	/**
		The next datagram to send, written into `out` (room for at least
		`config.maxDatagramSize`; path MTU discovery tries no more than its
		length). Returns its length, 0 when there is nothing to send now.
		Call until it returns 0.
	**/
	public function send(out:Bytes, now:Float):Int {
		__now = now;
		__pacedUntil = 0.0;
		if (state == CLOSED || state == DRAINING) {
			return 0;
		}
		var limit:Int = pathMtu.size;
		if (out.length < limit) {
			limit = out.length;
		}
		sendAddress = peerAddress;
		sendPort = peerPort;
		if (state < CLOSING && __pathResponses.length > 0 && __elsewhere(__pathResponses[0])) {
			return __sendPathResponse(out, limit, now);
		}
		if (!pathValidated) {
			var room:Float = 3 * __pathReceived - __pathSent;
			if (room < 64) {
				return 0;
			}
			if (room < limit) {
				limit = Std.int(room);
			}
		}
		if (isServer && !__addressValidated) {
			var room:Float = 3 * __bytesReceived - __bytesSent;
			if (room < 64) {
				recovery.amplificationBlocked = true;
				return 0;
			}
			recovery.amplificationBlocked = false;
			if (room < limit) {
				limit = Std.int(room);
			}
		}
		var w:QuicWriter = __writer;
		w.reset(out, 0, limit);

		if (state == CLOSING) {
			if (!__closeFramePending) {
				return 0;
			}
			__closeFramePending = false;
			for (space in 0...3) {
				if (__writeKey[space] != null && !recovery.isDiscarded(space)) {
					__buildPacket(space, w, now, 0, true);
				}
			}
			__bytesSent += w.position;
			__pathSent += w.position;
			return w.position;
		}

		var probe:Int = __mtuProbeSize(now, out.length);
		if (probe > 0) {
			w.reset(out, 0, probe);
			__mtuProbing = true;
			__buildPacket(APPLICATION, w, now, probe, false);
			__mtuProbing = false;
			if (w.position > 0) {
				__bytesSent += w.position;
				__pathSent += w.position;
				return w.position;
			}
			w.reset(out, 0, limit);
		}

		// The spaces with something to send, as bits.
		var wanting:Int = 0;
		var lastSpace:Int = -1;
		__open = 0;
		for (space in 0...3) {
			if (__writeKey[space] != null && !recovery.isDiscarded(space) && __wants(space, now)) {
				wanting |= 1 << space;
				lastSpace = space;
			}
		}
		if (wanting == 0) {
			return 0;
		}
		// Every datagram with a client's Initial, and every one with a
		// server's ack-eliciting Initial, is padded to 1200 bytes (RFC 9000 §14.1).
		var pad:Bool = wanting & (1 << INITIAL) != 0 && (!isServer || __cryptoSend[INITIAL].hasData(QuicReader.VARINT_BOUND) || __probes[INITIAL] > 0);
		// A PATH_CHALLENGE too, so the path is shown to carry that much (RFC 9000 §8.2.1).
		var challenge:Bool = __pathChallengePending;
		for (space in 0...3) {
			if (wanting & (1 << space) != 0) {
				var full:Bool = space == lastSpace && (pad || (challenge && space == APPLICATION));
				__buildPacket(space, w, now, full ? QuicPacketHeader.MIN_INITIAL_DATAGRAM : 0, false);
			}
		}
		if (!isServer && __sentHandshakePacket) {
			// RFC 9001 §4.9.1: a client is done with Initial keys once it sends a Handshake packet.
			__discardSpace(INITIAL, now);
		}
		__bytesSent += w.position;
		__pathSent += w.position;
		return w.position;
	}

	/**
		The size of a probe of the path's MTU to send now, or 0: once the
		handshake is confirmed, on a validated path, within the window and
		the pacer as any packet, and no larger than `room` or the peer's
		max_udp_payload_size.
	**/
	@:noCompletion private function __mtuProbeSize(now:Float, room:Int):Int {
		if (!pathMtuDiscovery || !handshakeConfirmed || !pathValidated || __writeKey[APPLICATION] == null) {
			return 0;
		}
		if (!pathMtu.started) {
			var ceiling:Int = config.pathMtuCeiling;
			if (peerParameters != null && peerParameters.maxUdpPayloadSize < ceiling) {
				ceiling = Std.int(peerParameters.maxUdpPayloadSize);
			}
			if (room < ceiling) {
				ceiling = room;
			}
			pathMtu.start(ceiling, now);
		}
		var size:Int = pathMtu.probeSize(now);
		if (size <= 0) {
			return 0;
		}
		var at:Float = recovery.sendTime(now);
		if (size > room || recovery.bytesInFlight + size > recovery.congestion.window || at > now) {
			// Not now: asked again on the next send, which the pacer's time wakes for.
			if (at > now && (__pacedUntil == 0 || at < __pacedUntil)) {
				__pacedUntil = at;
			}
			pathMtu.onProbeNotSent(size);
			return 0;
		}
		return size;
	}

	@:noCompletion private inline function __elsewhere(r:PathResponse):Bool {
		return r.address != null && (r.address != peerAddress || r.port != peerPort);
	}

	/** A PATH_RESPONSE to an address that is not the path in use: a packet of its own, sent there. **/
	@:noCompletion private function __sendPathResponse(out:Bytes, limit:Int, now:Float):Int {
		var r:PathResponse = __pathResponses.shift();
		if (__writeKey[APPLICATION] == null) {
			return 0;
		}
		var allowed:Int = r.received * 3;
		var w:QuicWriter = __writer;
		w.reset(out, 0, limit < allowed ? limit : allowed);
		__pathResponseFor = r;
		__buildPacket(APPLICATION, w, now, allowed >= QuicPacketHeader.MIN_INITIAL_DATAGRAM ? QuicPacketHeader.MIN_INITIAL_DATAGRAM : 0, false);
		__pathResponseFor = null;
		sendAddress = r.address;
		sendPort = r.port;
		__bytesSent += w.position;
		return w.position;
	}

	@:noCompletion private var __pathResponseFor:Null<PathResponse> = null;

	@:noCompletion private function __ackDue(space:Int, now:Float):Bool {
		if (__received[space].isEmpty()) {
			return false;
		}
		if (__ackPending[space]) {
			return true;
		}
		return space == APPLICATION && __elicitingSinceAck[space] > 0 && __ackDeadline > 0 && now >= __ackDeadline;
	}

	/** Whether `space` has a packet to send now; also sets its bit of `__open`, when that may carry data. **/
	@:noCompletion private function __wants(space:Int, now:Float):Bool {
		if (recovery.hasRoom && __hasData(space)) {
			var at:Float = space == APPLICATION ? recovery.sendTime(now) : now;
			if (at <= now) {
				__open |= 1 << space;
				return true;
			}
			__pacedUntil = at;
		}
		return __ackDue(space, now) || __probes[space] > 0;
	}

	/** Whether `space` has anything to send that must be acknowledged. **/
	@:noCompletion private function __hasData(space:Int):Bool {
		if (__cryptoSend[space].hasData(QuicReader.VARINT_BOUND)) {
			return true;
		}
		if (space != APPLICATION) {
			return false;
		}
		if (__pathChallengePending || __newCidPending.length > 0 || __handshakeDonePending || __maxDataPending || __maxStreamsPending[0] || __maxStreamsPending[1] || __pathResponses.length > 0
			|| __retirePending.length > 0 || __pingPending || __datagramsOut.length > 0) {
			return true;
		}
		for (s in __sendQueue) {
			if (__streamWants(s)) {
				return true;
			}
		}
		return false;
	}

	/**
		Whether a stream has anything to send but for the connection's flow
		control limit, and so stays queued. One held by that limit must: the
		MAX_DATA that lifts it names no stream, so nothing else would bring
		the stream back. One held by its own limit need not, since the
		MAX_STREAM_DATA that lifts that names it.
	**/
	@:noCompletion private function __streamPending(s:QuicStream):Bool {
		if (s.__resetPending || s.__stopPending || s.__maxStreamDataPending) {
			return true;
		}
		return s.__resetCode < 0 && s.canWrite && s.__send.hasData(s.__peerMaxData);
	}

	@:noCompletion private function __streamWants(s:QuicStream):Bool {
		if (s.__resetPending || s.__stopPending || s.__maxStreamDataPending) {
			return true;
		}
		if (s.__resetCode >= 0 || !s.canWrite) {
			return false;
		}
		var limit:Float = s.__peerMaxData;
		var connectionLimit:Float = s.__send.sentOffset + (__peerMaxData - __dataSent);
		if (connectionLimit < limit) {
			limit = connectionLimit;
		}
		return s.__send.hasData(limit);
	}

	/**
		Builds one packet for `space` into `w`. `padTo` pads it so the
		datagram reaches that size. `closeOnly` sends the CONNECTION_CLOSE and
		nothing else.
	**/
	@:noCompletion private function __buildPacket(space:Int, w:QuicWriter, now:Float, padTo:Int, closeOnly:Bool):Void {
		var start:Int = w.position;
		if (w.remaining < 64) {
			return;
		}
		var key:QuicPacketKey = __writeKey[space];
		var hp:QuicHeaderProtection = __writeHp[space];
		var pn:Float = __nextPn[space];
		if (space == APPLICATION && pn >= __skipAt && !closeOnly) {
			// Now and then a number is left out, so that a peer acknowledging
			// it is caught acknowledging what it never received.
			recovery.skip(APPLICATION, pn);
			pn += 1;
			__nextPn[space] = pn;
			__skipAt = pn + SKIP_MIN + (__random(1).get(0) << 2);
		}
		var pnLength:Int = QuicPacketNumber.encodedLength(pn, recovery.largestAcked[space]);
		if (pnLength < 2) {
			pnLength = 2;
		}
		var pnOffset:Int;
		if (space == APPLICATION) {
			pnOffset = QuicPacketHeader.writeShort(w, remoteCid, 0, remoteCid.length, pn, pnLength, keyPhase == 1);
		} else {
			var type:QuicPacketType = space == INITIAL ? QuicPacketType.INITIAL : QuicPacketType.HANDSHAKE;
			var token:Null<Bytes> = space == INITIAL && !isServer ? __token : null;
			pnOffset = QuicPacketHeader.writeLong(w, version, type, remoteCid, 0, remoteCid.length, localCid, 0, localCid.length, token, 0,
				token == null ? 0 : token.length, pn, pnLength, 2);
		}
		var payloadStart:Int = w.position;
		var limit:Int = w.limit;
		w.limit = limit - QuicAead.TAG_LENGTH;
		var packet:QuicSentPacket = recovery.pool.take(pn, now);
		var eliciting:Bool = false;

		if (closeOnly) {
			var application:Bool = closeApplication && space == APPLICATION;
			var code:Float = closeApplication && !application ? QuicTransportError.APPLICATION_ERROR : closeCode;
			var reason:Bytes = Bytes.ofString(application || !closeApplication ? closeReason : "");
			var reasonLength:Int = reason.length > 64 ? 64 : reason.length;
			QuicFrameWriter.connectionClose(w, application, code, 0.0, reason, 0, reasonLength);
		} else if (__mtuProbing) {
			// PING and PADDING alone: a probe is more likely lost than any
			// other packet, and nothing else should be lost with it.
			QuicFrameWriter.ping(w);
			packet.addKind(QuicSentFrame.PING);
			packet.mtuProbe = true;
			eliciting = true;
		} else {
			if (__ackDue(space, now)) {
				__writeAck(space, w, now, packet);
			}
			var probe:Bool = __probes[space] > 0;
			if ((probe || __open & (1 << space) != 0 || __pathResponseFor != null) && w.remaining > 24) {
				if (__writeEliciting(space, w, packet)) {
					eliciting = true;
				}
				if (probe && !eliciting && w.remaining > 0) {
					QuicFrameWriter.ping(w);
					packet.addKind(QuicSentFrame.PING);
					eliciting = true;
				}
			}
			if (probe && eliciting) {
				__probes[space]--;
			}
			if (space == APPLICATION) {
				if (eliciting) {
					__ackOnlyInARow = 0;
				} else if (w.position > payloadStart && ++__ackOnlyInARow >= ACK_ONLY_BEFORE_PING && w.remaining > 0) {
					// Nothing acknowledges a packet that only acknowledges: a
					// PING now and then has the peer say which of these it has,
					// so they need not be reported again (RFC 9000 §13.2.4).
					QuicFrameWriter.ping(w);
					packet.addKind(QuicSentFrame.PING);
					eliciting = true;
					__ackOnlyInARow = 0;
				}
			}
		}
		if (w.position == payloadStart) {
			w.position = start;
			w.limit = limit;
			recovery.pool.give(packet);
			return;
		}
		// The header protection sample needs four bytes from the packet number on.
		var short:Int = 4 - (w.position - pnOffset);
		if (short > 0) {
			w.zeros(short);
		}
		var padded:Bool = false;
		if (padTo > 0 && w.position + QuicAead.TAG_LENGTH < padTo) {
			var fill:Int = padTo - QuicAead.TAG_LENGTH - w.position;
			if (fill > w.remaining) {
				fill = w.remaining;
			}
			w.zeros(fill);
			padded = true;
		}
		w.limit = limit;
		var payloadEnd:Int = w.position;
		if (space != APPLICATION) {
			QuicPacketHeader.finishLong(w, pnOffset, 2, payloadEnd + QuicAead.TAG_LENGTH);
		}
		key.seal(w.bytes, start, payloadStart, payloadEnd - payloadStart, pn);
		hp.apply(w.bytes, start, pnOffset, pnLength);
		w.position = payloadEnd + QuicAead.TAG_LENGTH;

		packet.size = w.position - start;
		packet.ackEliciting = eliciting;
		packet.inFlight = eliciting || padded;
		__nextPn[space] = pn + 1;
		recovery.onPacketSent(space, packet, now);
		if (space == HANDSHAKE) {
			__sentHandshakePacket = true;
		}
		if (eliciting && !__elicitingSentSinceReceive && __idleTimeout > 0) {
			__elicitingSentSinceReceive = true;
			__idleDeadline = now + Math.max(__idleTimeout, 3 * recovery.ptoDuration());
		}
	}

	@:noCompletion private function __writeAck(space:Int, w:QuicWriter, now:Float, packet:QuicSentPacket):Void {
		var set:QuicRangeSet = __received[space];
		var ranges:Array<Float> = __ackRanges;
		var count:Int = 0;
		var i:Int = set.count - 1;
		while (i >= 0) {
			ranges[count * 2] = set.endAt(i) - 1;
			ranges[count * 2 + 1] = set.startAt(i);
			count++;
			i--;
		}
		var delay:Float = 0.0;
		if (space == APPLICATION) {
			var micros:Float = (now - __largestReceivedTime[space]) * 1000000;
			delay = Math.ffloor(micros / Math.pow(2, config.ackDelayExponent));
			if (delay < 0) {
				delay = 0;
			}
		}
		// Fewer ranges when they do not fit: the oldest are the ones to drop.
		while (count > 1 && QuicFrameWriter.ackSize(ranges, count, delay) > w.remaining) {
			count--;
		}
		if (QuicFrameWriter.ackSize(ranges, count, delay) > w.remaining) {
			return;
		}
		QuicFrameWriter.ack(w, ranges, count, delay);
		packet.largestAcknowledged = ranges[0];
		__ackPending[space] = false;
		__elicitingSinceAck[space] = 0;
		if (space == APPLICATION) {
			__ackDeadline = 0.0;
		}
	}

	/** Writes what must be acknowledged: control frames, CRYPTO, stream data, datagrams. True when anything was. **/
	@:noCompletion private function __writeEliciting(space:Int, w:QuicWriter, packet:QuicSentPacket):Bool {
		var wrote:Bool = false;
		if (__pathResponseFor != null) {
			if (w.remaining >= 9) {
				QuicFrameWriter.path(w, true, __pathResponseFor.data, 0);
				packet.addKind(QuicSentFrame.PATH_RESPONSE);
				return true;
			}
			return false;
		}
		if (space == APPLICATION) {
			if (__handshakeDonePending && w.remaining >= 1) {
				QuicFrameWriter.handshakeDone(w);
				packet.addKind(QuicSentFrame.HANDSHAKE_DONE);
				__handshakeDonePending = false;
				wrote = true;
			}
			if (__maxDataPending && w.remaining >= 9) {
				QuicFrameWriter.maxData(w, __localMaxData);
				packet.addKind(QuicSentFrame.MAX_DATA);
				__maxDataPending = false;
				wrote = true;
			}
			for (kind in 0...2) {
				if (__maxStreamsPending[kind] && w.remaining >= 9) {
					QuicFrameWriter.maxStreams(w, kind == 0, __localMaxStreams[kind]);
					packet.addKind(kind == 0 ? QuicSentFrame.MAX_STREAMS_BIDI : QuicSentFrame.MAX_STREAMS_UNI);
					__maxStreamsPending[kind] = false;
					wrote = true;
				}
			}
			if (__pathChallengePending && w.remaining >= 9) {
				QuicFrameWriter.path(w, false, __pathChallenge, 0);
				packet.addKind(QuicSentFrame.PATH_CHALLENGE);
				__pathChallengePending = false;
				wrote = true;
			}
			while (__newCidPending.length > 0 && w.remaining >= 60) {
				var sequence:Float = __newCidPending.shift();
				for (c in __issued) {
					if (c.sequence == sequence) {
						QuicFrameWriter.newConnectionId(w, sequence, 0.0, c.cid, 0, c.cid.length, c.token, 0);
						packet.add(QuicSentFrame.NEW_CONNECTION_ID, sequence, 0.0, 0, false);
						wrote = true;
					}
				}
			}
			while (__pathResponses.length > 0 && !__elsewhere(__pathResponses[0]) && w.remaining >= 9) {
				QuicFrameWriter.path(w, true, __pathResponses.shift().data, 0);
				packet.addKind(QuicSentFrame.PATH_RESPONSE);
				wrote = true;
			}
			while (__retirePending.length > 0 && w.remaining >= 9) {
				var sequence:Float = __retirePending.shift();
				QuicFrameWriter.retireConnectionId(w, sequence);
				packet.add(QuicSentFrame.RETIRE_CONNECTION_ID, sequence, 0.0, 0, false);
				wrote = true;
			}
			if (__pingPending && w.remaining >= 1) {
				QuicFrameWriter.ping(w);
				packet.addKind(QuicSentFrame.PING);
				__pingPending = false;
				wrote = true;
			}
		}

		// CRYPTO
		var crypto:QuicSendBuffer = __cryptoSend[space];
		var chunk:QuicChunk = __chunk;
		while (w.remaining > 20 && crypto.next(w.remaining - 17, QuicReader.VARINT_BOUND, chunk)) {
			w.u8(QuicFrameType.CRYPTO);
			w.varint(chunk.offset);
			w.varintInt(chunk.length);
			crypto.copy(chunk.offset, chunk.length, w.bytes, w.position);
			w.position += chunk.length;
			packet.add(QuicSentFrame.CRYPTO, space, chunk.offset, chunk.length, false);
			wrote = true;
		}

		if (space != APPLICATION) {
			return wrote;
		}

		// Streams, each in turn, the one served moving to the back.
		var served:Int = 0;
		var queued:Int = __sendQueue.length;
		while (served < queued && w.remaining > 24 && __sendQueue.length > 0) {
			var s:QuicStream = __sendQueue.shift();
			served++;
			if (__writeStream(s, w, packet)) {
				wrote = true;
			}
			if (__streamPending(s)) {
				__sendQueue.push(s);
			}
		}

		while (__datagramsOut.length > 0) {
			var d:Bytes = __datagramsOut[0];
			if (w.remaining < d.length + 3) {
				if (d.length > maxDatagramPayload) {
					// The path no longer carries packets that large: dropped,
					// as the network might have, and not left in the way.
					__datagramsOut.shift();
					continue;
				}
				break;
			}
			__datagramsOut.shift();
			QuicFrameWriter.datagram(w, d, 0, d.length, true);
			packet.addKind(QuicSentFrame.DATAGRAM);
			wrote = true;
		}
		return wrote;
	}

	@:noCompletion private function __writeStream(s:QuicStream, w:QuicWriter, packet:QuicSentPacket):Bool {
		var wrote:Bool = false;
		var id:Float = s.id;
		if (s.__resetPending && w.remaining >= 25) {
			QuicFrameWriter.resetStream(w, id, s.__resetCode, s.__send.sentOffset);
			packet.add(QuicSentFrame.RESET_STREAM, id, 0.0, 0, false);
			s.__resetPending = false;
			wrote = true;
		}
		if (s.__stopPending && w.remaining >= 17) {
			QuicFrameWriter.stopSending(w, id, s.__stopCode);
			packet.add(QuicSentFrame.STOP_SENDING, id, 0.0, 0, false);
			s.__stopPending = false;
			wrote = true;
		}
		if (s.__maxStreamDataPending && w.remaining >= 17) {
			QuicFrameWriter.maxStreamData(w, id, s.__localMaxData);
			packet.add(QuicSentFrame.MAX_STREAM_DATA, id, 0.0, 0, false);
			s.__maxStreamDataPending = false;
			wrote = true;
		}
		if (s.__resetCode >= 0 || !s.canWrite) {
			return wrote;
		}
		var send:QuicSendBuffer = s.__send;
		var chunk:QuicChunk = __chunk;
		var limit:Float = s.__peerMaxData;
		var connectionLimit:Float = send.sentOffset + (__peerMaxData - __dataSent);
		if (connectionLimit < limit) {
			limit = connectionLimit;
		}
		// The frame header at its largest: type, an 8-byte ID, offset and length.
		var room:Int = w.remaining - 19;
		if (room < 1 && !(send.finWritten && !send.finSent)) {
			return wrote;
		}
		var before:Float = send.sentOffset;
		if (!send.next(room < 0 ? 0 : room, limit, chunk)) {
			return wrote;
		}
		__dataSent += send.sentOffset - before;
		if (s.onWritable != null && !s.__wentOut && send.sentOffset > before) {
			s.__wentOut = true;
			__wentOut.push(s);
		}
		QuicFrameWriter.stream(w, id, chunk.offset, null, 0, 0, chunk.fin, true);
		// `stream` wrote a length of 0 with no data: write the real length and the data.
		w.position -= 1;
		w.varintInt(chunk.length);
		send.copy(chunk.offset, chunk.length, w.bytes, w.position);
		w.position += chunk.length;
		packet.add(QuicSentFrame.STREAM, id, chunk.offset, chunk.length, chunk.fin);
		return true;
	}

	// --------------------------------------------------------------- close

	@:noCompletion private function __closeWith(code:Int, reason:String):Void {
		__enterClosing(code, reason, false);
	}

	@:noCompletion private function __enterClosing(code:Float, reason:String, application:Bool):Void {
		if (state >= CLOSING) {
			return;
		}
		closeCode = code;
		closeReason = reason;
		closeApplication = application;
		state = CLOSING;
		__closeFramePending = true;
		__closeDeadline = __now + 3 * recovery.ptoDuration();
		__reportClosed();
	}

	@:noCompletion private function __enterDraining(now:Float):Void {
		if (state == DRAINING || state == CLOSED) {
			return;
		}
		state = DRAINING;
		__closeDeadline = now + 3 * recovery.ptoDuration();
		__reportClosed();
	}

	@:noCompletion private function __finishClose():Void {
		state = CLOSED;
		__reportClosed();
	}

	@:noCompletion private function __reportClosed():Void {
		if (!__closedReported) {
			__closedReported = true;
			if (onClosed != null) {
				onClosed();
			}
		}
	}

	// ----------------------------------------------------------- key update

	@:noCompletion private function __rotateWriteKeys():Void {
		__writeSecret = QuicKeyMaterial.nextSecret(__suite, version, __writeSecret);
		__writeKey[APPLICATION] = QuicKeyMaterial.packetKey(__suite, version, __writeSecret);
		keyPhase ^= 1;
		__keyUpdateAllowed = false;
		__firstPnInWritePhase = __nextPn[APPLICATION];
	}

	@:noCompletion private function __rotateReadKeys(pn:Float, now:Float):Void {
		__previousReadKey = __readKey[APPLICATION];
		__previousReadUntil = now + 3 * recovery.ptoDuration();
		__readKey[APPLICATION] = __nextReadKey;
		__readSecret = QuicKeyMaterial.nextSecret(__suite, version, __readSecret);
		__nextReadKey = QuicKeyMaterial.packetKey(__suite, version, QuicKeyMaterial.nextSecret(__suite, version, __readSecret));
		__readPhase ^= 1;
		__firstPnInReadPhase = pn;
		if (keyPhase != __readPhase) {
			// The peer updated: follow, so both send in the new phase.
			__rotateWriteKeys();
		}
	}

	// ------------------------------------------------------------- helpers

	@:noCompletion private static function __random(length:Int):Bytes {
		var random:Bytes = crossbyte.crypto.SecureRandom.getSecureRandomBytes(length);
		var out:Bytes = Bytes.alloc(length);
		out.blit(0, random, 0, length);
		return out;
	}
}

private typedef PathResponse = {
	var data:Bytes;
	var address:Null<String>;
	var port:Int;
	var received:Int;
}

/** A connection ID this side issued, its place in the order issued, and its stateless reset token. **/
typedef IssuedCid = {
	var sequence:Float;
	var cid:Bytes;
	var token:Bytes;
}

private typedef PeerCid = {
	var sequence:Float;
	var cid:Bytes;
	var token:Bytes;
}
