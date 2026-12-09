package crossbyte._internal.quic;

/**
	Loss detection and congestion control as RFC 9002 gives them: an RTT
	estimate, packet and time thresholds for declaring loss, a probe timeout
	when acknowledgements stop coming, and NewReno's window.

	It keeps the sent packets of each packet number space and tells its
	listener which were acknowledged and which were lost; what that means for
	the frames inside is the connection's business. Times are seconds, as
	`haxe.Timer.stamp()` gives them.
**/
final class QuicRecovery {
	public static inline var PACKET_THRESHOLD:Int = 3;
	public static inline var TIME_THRESHOLD:Float = 1.125;
	public static inline var GRANULARITY:Float = 0.001;
	public static inline var INITIAL_RTT:Float = 0.333;
	public static inline var PERSISTENT_CONGESTION_THRESHOLD:Float = 3.0;

	public var maxDatagramSize:Int;

	public var latestRtt(default, null):Float = 0.0;
	public var smoothedRtt(default, null):Float = INITIAL_RTT;
	public var rttVariance(default, null):Float = INITIAL_RTT / 2;
	public var minRtt(default, null):Float = 0.0;
	public var hasRttSample(default, null):Bool = false;
	@:noCompletion private var __firstRttSampleTime:Float = 0.0;

	/** The peer's max_ack_delay, in seconds. **/
	public var maxAckDelay:Float = 0.025;

	/** Probe timeouts since the last acknowledgement that confirmed progress. **/
	public var ptoCount(default, null):Int = 0;

	/** When `onTimeout` is next due, or 0 for not at all. **/
	public var lossDetectionTimer(default, null):Float = 0.0;

	public var bytesInFlight(default, null):Int = 0;
	public var congestionWindow(default, null):Int;
	public var slowStartThreshold(default, null):Float = Math.POSITIVE_INFINITY;
	@:noCompletion private var __recoveryStart:Float = -1.0;

	/** Set by the connection: 1-RTT probes wait for it (RFC 9002 §6.2.1). **/
	public var handshakeConfirmed:Bool = false;

	/** Set by the connection: whether the peer has validated this side's address, so a client need not probe without data. **/
	public var peerValidatedAddress:Bool = false;

	/** Set by the connection: a server held by the anti-amplification limit arms no probe. **/
	public var amplificationBlocked:Bool = false;

	public final sent:Array<Array<QuicSentPacket>> = [[], [], []];
	public final largestAcked:Array<Float> = [-1.0, -1.0, -1.0];
	@:noCompletion private final __lossTime:Array<Float> = [0.0, 0.0, 0.0];
	@:noCompletion private final __lastAckEliciting:Array<Float> = [0.0, 0.0, 0.0];
	@:noCompletion private final __ackElicitingInFlight:Array<Int> = [0, 0, 0];
	@:noCompletion private final __discarded:Array<Bool> = [false, false, false];

	public var onAcked:Null<(space:Int, packet:QuicSentPacket) -> Void> = null;
	public var onLost:Null<(space:Int, packet:QuicSentPacket) -> Void> = null;

	public function new(maxDatagramSize:Int = 1200) {
		this.maxDatagramSize = maxDatagramSize;
		congestionWindow = initialWindow();
	}

	public inline function initialWindow():Int {
		var a:Int = 10 * maxDatagramSize;
		var b:Int = 14720 > 2 * maxDatagramSize ? 14720 : 2 * maxDatagramSize;
		return a < b ? a : b;
	}

	public inline function minimumWindow():Int {
		return 2 * maxDatagramSize;
	}

	/** Room the congestion window leaves for more in flight. **/
	public var congestionRoom(get, never):Int;

	private inline function get_congestionRoom():Int {
		return congestionWindow > bytesInFlight ? congestionWindow - bytesInFlight : 0;
	}

	public function onPacketSent(space:Int, packet:QuicSentPacket, now:Float):Void {
		sent[space].push(packet);
		if (packet.inFlight) {
			bytesInFlight += packet.size;
			if (packet.ackEliciting) {
				__lastAckEliciting[space] = now;
				__ackElicitingInFlight[space]++;
			}
			setLossDetectionTimer(now);
		}
	}

	/**
		Applies an ACK frame received in `space`, its delay already in seconds.
		`nextPacketNumber` is the next this side would send there: an ACK
		of anything at or past it is false, PROTOCOL_VIOLATION.
	**/
	public function onAckReceived(space:Int, frame:QuicFrame, ackDelay:Float, nextPacketNumber:Float, now:Float):Bool {
		if (frame.largestAcknowledged >= nextPacketNumber) {
			return false;
		}
		if (frame.largestAcknowledged > largestAcked[space]) {
			largestAcked[space] = frame.largestAcknowledged;
		}
		var list:Array<QuicSentPacket> = sent[space];
		var kept:Array<QuicSentPacket> = [];
		var newlyAcked:Array<QuicSentPacket> = [];
		for (p in list) {
			if (frame.acknowledges(p.packetNumber)) {
				newlyAcked.push(p);
			} else {
				kept.push(p);
			}
		}
		if (newlyAcked.length == 0) {
			return true;
		}
		__replace(space, kept);

		var largestNewly:QuicSentPacket = newlyAcked[newlyAcked.length - 1];
		var anyEliciting:Bool = false;
		for (p in newlyAcked) {
			if (p.ackEliciting) {
				anyEliciting = true;
				__ackElicitingInFlight[space]--;
			}
		}
		if (largestNewly.packetNumber == frame.largestAcknowledged && anyEliciting) {
			latestRtt = now - largestNewly.timeSent;
			__updateRtt(space == 2 ? ackDelay : 0.0, now);
		}

		var lost:Array<QuicSentPacket> = __detectLost(space, now);
		__onLost(space, lost, now);
		for (p in newlyAcked) {
			if (p.inFlight) {
				bytesInFlight -= p.size;
				if (!__inRecovery(p.timeSent)) {
					if (congestionWindow < slowStartThreshold) {
						congestionWindow += p.size;
					} else {
						congestionWindow += Std.int(maxDatagramSize * p.size / congestionWindow);
					}
				}
			}
			if (onAcked != null) {
				onAcked(space, p);
			}
		}
		if (peerValidatedAddress) {
			ptoCount = 0;
		}
		setLossDetectionTimer(now);
		return true;
	}

	@:noCompletion private function __updateRtt(ackDelay:Float, now:Float):Void {
		if (!hasRttSample) {
			hasRttSample = true;
			__firstRttSampleTime = now;
			minRtt = latestRtt;
			smoothedRtt = latestRtt;
			rttVariance = latestRtt / 2;
			return;
		}
		if (latestRtt < minRtt) {
			minRtt = latestRtt;
		}
		if (handshakeConfirmed && ackDelay > maxAckDelay) {
			ackDelay = maxAckDelay;
		}
		var adjusted:Float = latestRtt;
		if (latestRtt >= minRtt + ackDelay) {
			adjusted = latestRtt - ackDelay;
		}
		var difference:Float = smoothedRtt - adjusted;
		rttVariance = 0.75 * rttVariance + 0.25 * (difference < 0 ? -difference : difference);
		smoothedRtt = 0.875 * smoothedRtt + 0.125 * adjusted;
	}

	@:noCompletion private function __detectLost(space:Int, now:Float):Array<QuicSentPacket> {
		__lossTime[space] = 0.0;
		var lost:Array<QuicSentPacket> = [];
		var largest:Float = largestAcked[space];
		if (largest < 0) {
			return lost;
		}
		var delay:Float = TIME_THRESHOLD * (latestRtt > smoothedRtt ? latestRtt : smoothedRtt);
		if (delay < GRANULARITY) {
			delay = GRANULARITY;
		}
		var kept:Array<QuicSentPacket> = [];
		for (p in sent[space]) {
			if (p.packetNumber > largest) {
				kept.push(p);
				continue;
			}
			// timeSent + delay, the same sum the loss timer is set to: written as
			// timeSent <= now - delay it can round the other way at that very
			// instant, and the timer would fire and be set again forever.
			if (p.timeSent + delay <= now || largest >= p.packetNumber + PACKET_THRESHOLD) {
				lost.push(p);
				if (p.ackEliciting) {
					__ackElicitingInFlight[space]--;
				}
			} else {
				kept.push(p);
				var at:Float = p.timeSent + delay;
				if (__lossTime[space] == 0 || at < __lossTime[space]) {
					__lossTime[space] = at;
				}
			}
		}
		if (lost.length > 0) {
			__replace(space, kept);
		}
		return lost;
	}

	@:noCompletion private function __onLost(space:Int, lost:Array<QuicSentPacket>, now:Float):Void {
		if (lost.length == 0) {
			return;
		}
		var lastLossSent:Float = 0.0;
		var earliestEliciting:Float = Math.POSITIVE_INFINITY;
		var latestEliciting:Float = 0.0;
		for (p in lost) {
			if (p.inFlight) {
				bytesInFlight -= p.size;
				if (p.timeSent > lastLossSent) {
					lastLossSent = p.timeSent;
				}
			}
			if (p.ackEliciting) {
				if (p.timeSent < earliestEliciting) {
					earliestEliciting = p.timeSent;
				}
				if (p.timeSent > latestEliciting) {
					latestEliciting = p.timeSent;
				}
			}
			if (onLost != null) {
				onLost(space, p);
			}
		}
		if (lastLossSent > 0) {
			__congestionEvent(lastLossSent, now);
		}
		// Persistent congestion (RFC 9002 §7.6): ack-eliciting losses spanning
		// three probe timeouts, all sent after the first RTT sample.
		if (hasRttSample && earliestEliciting > __firstRttSampleTime) {
			var duration:Float = (smoothedRtt + Math.max(4 * rttVariance, GRANULARITY) + maxAckDelay) * PERSISTENT_CONGESTION_THRESHOLD;
			if (latestEliciting - earliestEliciting > duration) {
				congestionWindow = minimumWindow();
				__recoveryStart = -1.0;
			}
		}
	}

	@:noCompletion private inline function __inRecovery(sentTime:Float):Bool {
		return sentTime <= __recoveryStart;
	}

	@:noCompletion private function __congestionEvent(sentTime:Float, now:Float):Void {
		if (__inRecovery(sentTime)) {
			return;
		}
		__recoveryStart = now;
		slowStartThreshold = congestionWindow * 0.5;
		congestionWindow = Std.int(Math.max(slowStartThreshold, minimumWindow()));
	}

	/** The earliest loss time of any space, with its space; 0 and -1 for none. **/
	@:noCompletion private function __lossTimeAndSpace():Float {
		var time:Float = 0.0;
		for (s in 0...3) {
			if (__lossTime[s] != 0 && (time == 0 || __lossTime[s] < time)) {
				time = __lossTime[s];
				__timerSpace = s;
			}
		}
		return time;
	}

	@:noCompletion private var __timerSpace:Int = -1;

	/** The probe timeout's duration now, before backing off. **/
	public function ptoDuration():Float {
		return smoothedRtt + Math.max(4 * rttVariance, GRANULARITY);
	}

	@:noCompletion private function __ptoTimeAndSpace(now:Float):Float {
		var duration:Float = ptoDuration() * Math.pow(2, ptoCount);
		var anyInFlight:Bool = __ackElicitingInFlight[0] > 0 || __ackElicitingInFlight[1] > 0 || __ackElicitingInFlight[2] > 0;
		if (!anyInFlight) {
			// A client that has not had its address validated probes anyway, so
			// a lost server flight cannot deadlock the handshake.
			__timerSpace = __discarded[0] ? 1 : 0;
			return now + duration;
		}
		var timeout:Float = Math.POSITIVE_INFINITY;
		__timerSpace = -1;
		for (s in 0...3) {
			if (__ackElicitingInFlight[s] <= 0 || __discarded[s]) {
				continue;
			}
			var d:Float = duration;
			if (s == 2) {
				if (!handshakeConfirmed) {
					break;
				}
				d += maxAckDelay * Math.pow(2, ptoCount);
			}
			var t:Float = __lastAckEliciting[s] + d;
			if (t < timeout) {
				timeout = t;
				__timerSpace = s;
			}
		}
		return timeout == Math.POSITIVE_INFINITY ? 0.0 : timeout;
	}

	public function setLossDetectionTimer(now:Float):Void {
		var lossTime:Float = __lossTimeAndSpace();
		if (lossTime != 0) {
			lossDetectionTimer = lossTime;
			return;
		}
		if (amplificationBlocked) {
			lossDetectionTimer = 0.0;
			return;
		}
		var anyInFlight:Bool = __ackElicitingInFlight[0] > 0 || __ackElicitingInFlight[1] > 0 || __ackElicitingInFlight[2] > 0;
		if (!anyInFlight && peerValidatedAddress) {
			lossDetectionTimer = 0.0;
			return;
		}
		lossDetectionTimer = __ptoTimeAndSpace(now);
	}

	/**
		The loss detection timer fired. Returns the packet number space to
		send probes in, or -1 when the timer declared packets lost instead
		(their frames are queued again through `onLost`).
	**/
	public function onTimeout(now:Float):Int {
		var lossTime:Float = __lossTimeAndSpace();
		if (lossTime != 0) {
			var space:Int = __timerSpace;
			__onLost(space, __detectLost(space, now), now);
			setLossDetectionTimer(now);
			return -1;
		}
		__ptoTimeAndSpace(now);
		var probe:Int = __timerSpace;
		ptoCount++;
		setLossDetectionTimer(now);
		return probe;
	}

	/** Forgets a packet number space whose keys are gone (RFC 9002 §6.4): what was in flight there no longer counts. **/
	public function discardSpace(space:Int, now:Float):Void {
		if (__discarded[space]) {
			return;
		}
		__discarded[space] = true;
		for (p in sent[space]) {
			if (p.inFlight) {
				bytesInFlight -= p.size;
			}
		}
		__replace(space, []);
		__ackElicitingInFlight[space] = 0;
		__lossTime[space] = 0.0;
		__lastAckEliciting[space] = 0.0;
		ptoCount = 0;
		setLossDetectionTimer(now);
	}

	/**
		Forgets what was sent in `space` without giving the space up: after a
		Retry or a Version Negotiation, what went before will never be
		acknowledged, and is sent again rather than declared lost.
	**/
	public function forget(space:Int, now:Float):Void {
		for (p in sent[space]) {
			if (p.inFlight) {
				bytesInFlight -= p.size;
			}
		}
		__replace(space, []);
		__ackElicitingInFlight[space] = 0;
		__lossTime[space] = 0.0;
		__lastAckEliciting[space] = 0.0;
		largestAcked[space] = -1.0;
		ptoCount = 0;
		setLossDetectionTimer(now);
	}

	/** The peer is at another host now: a fresh congestion window and RTT estimate for the new path (RFC 9000 §9.4). **/
	public function resetPath():Void {
		congestionWindow = initialWindow();
		slowStartThreshold = Math.POSITIVE_INFINITY;
		__recoveryStart = -1.0;
		hasRttSample = false;
		smoothedRtt = INITIAL_RTT;
		rttVariance = INITIAL_RTT / 2;
		minRtt = 0.0;
	}

	public inline function isDiscarded(space:Int):Bool {
		return __discarded[space];
	}

	public function ackElicitingInFlight(space:Int):Int {
		return __ackElicitingInFlight[space];
	}

	@:noCompletion private inline function __replace(space:Int, list:Array<QuicSentPacket>):Void {
		sent[space] = list;
	}
}
