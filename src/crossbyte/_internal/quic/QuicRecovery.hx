package crossbyte._internal.quic;

/**
	Loss detection and congestion control as RFC 9002 gives them: an RTT
	estimate, packet and time thresholds for declaring loss, a probe timeout
	when acknowledgements stop coming. How much may be in flight is
	`congestion`'s to say.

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

	/** How much may be in flight, and when the next packet may go. **/
	public final congestion:QuicCongestion;

	/** Where the records of sent packets come from, and go back to. **/
	public var pool:QuicPacketPool = new QuicPacketPool();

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

	/** Set by the connection: 1-RTT probes wait for it (RFC 9002 §6.2.1). **/
	public var handshakeConfirmed:Bool = false;

	/** Set by the connection: whether the peer has validated this side's address, so a client need not probe without data. **/
	public var peerValidatedAddress:Bool = false;

	/** Set by the connection: a server held by the anti-amplification limit arms no probe. **/
	public var amplificationBlocked:Bool = false;

	public final sent:Array<QuicSentLog> = [new QuicSentLog(), new QuicSentLog(), new QuicSentLog()];
	public final largestAcked:Array<Float> = [-1.0, -1.0, -1.0];
	@:noCompletion private final __lossTime:Array<Float> = [0.0, 0.0, 0.0];
	@:noCompletion private final __lastAckEliciting:Array<Float> = [0.0, 0.0, 0.0];
	@:noCompletion private final __ackElicitingInFlight:Array<Int> = [0, 0, 0];
	@:noCompletion private final __discarded:Array<Bool> = [false, false, false];

	public var onAcked:Null<(space:Int, packet:QuicSentPacket) -> Void> = null;
	public var onLost:Null<(space:Int, packet:QuicSentPacket) -> Void> = null;

	// The 1-RTT packet numbers most recently skipped, never sent: an ACK of one is a lie.
	@:noCompletion private final __skipped:Array<Float> = [];

	// What the ACK being read acknowledged, and what it showed lost, oldest first.
	@:noCompletion private final __acked:Array<QuicSentPacket> = [];
	@:noCompletion private final __lost:Array<QuicSentPacket> = [];

	public function new(maxDatagramSize:Int = 1200) {
		congestion = new QuicCongestion(maxDatagramSize);
	}

	/** Bytes the congestion window allows in flight. **/
	public var congestionWindow(get, never):Int;

	private inline function get_congestionWindow():Int {
		return Std.int(congestion.window);
	}

	/**
		Whether the window allows another packet. One may be sent whole while
		there is any room at all, as every QUIC stack does: cut to fit, the
		last of each window would be a scrap.
	**/
	public var hasRoom(get, never):Bool;

	private inline function get_hasRoom():Bool {
		return bytesInFlight < congestion.window;
	}

	/** When the next packet of data may go, as far as pacing it goes: `now`, or later. **/
	public inline function sendTime(now:Float):Float {
		return congestion.sendTime(congestion.maxDatagramSize, hasRttSample ? smoothedRtt : 0.0, now);
	}

	/**
		`packetNumber`, the next in `space`, is skipped: never sent, so a peer
		that acknowledges it is acknowledging what it never received, as one
		that inflates its acknowledgements to speed its sender up would (RFC
		9000 §21.4). The last few are remembered.
	**/
	public function skip(space:Int, packetNumber:Float):Void {
		sent[space].skip(packetNumber);
		__skipped.push(packetNumber);
		if (__skipped.length > 8) {
			__skipped.shift();
		}
	}

	@:noCompletion private inline function __isSkipped(packetNumber:Float):Bool {
		return __skipped.indexOf(packetNumber) >= 0;
	}

	public function onPacketSent(space:Int, packet:QuicSentPacket, now:Float):Void {
		sent[space].push(packet);
		if (packet.inFlight) {
			bytesInFlight += packet.size;
			if (packet.ackEliciting) {
				__lastAckEliciting[space] = now;
				__ackElicitingInFlight[space]++;
				congestion.onSent(packet.size);
			}
			setLossDetectionTimer(now);
		}
	}

	/**
		Applies an ACK frame received in `space`, its delay already in seconds.
		`nextPacketNumber` is the next this side would send there: an ACK
		of anything at or past it, or of a number skipped, is false,
		PROTOCOL_VIOLATION.
	**/
	public function onAckReceived(space:Int, frame:QuicFrame, ackDelay:Float, nextPacketNumber:Float, now:Float):Bool {
		if (frame.largestAcknowledged >= nextPacketNumber) {
			return false;
		}
		if (space == 2 && __skipped.length > 0) {
			for (s in __skipped) {
				for (i in 0...frame.ackRangeCount) {
					if (s <= frame.ackRanges[i * 2] && s >= frame.ackRanges[i * 2 + 1]) {
						return false;
					}
				}
			}
		}
		if (frame.largestAcknowledged > largestAcked[space]) {
			largestAcked[space] = frame.largestAcknowledged;
		}
		var acked:Array<QuicSentPacket> = __acked;
		acked.resize(0);
		__takeAcked(sent[space], frame, acked);
		if (acked.length == 0) {
			return true;
		}

		var largest:QuicSentPacket = acked[acked.length - 1];
		var anyEliciting:Bool = false;
		for (p in acked) {
			if (p.ackEliciting) {
				anyEliciting = true;
				__ackElicitingInFlight[space]--;
			}
		}
		if (largest.packetNumber == frame.largestAcknowledged && anyEliciting) {
			latestRtt = now - largest.timeSent;
			__updateRtt(space == 2 ? ackDelay : 0.0, now);
			if (space == 2) {
				congestion.onRtt(latestRtt, largest.packetNumber, nextPacketNumber);
			}
		}

		var inFlightBefore:Int = bytesInFlight;
		__detectLost(space, now);
		__settleLost(space, now);
		var bytes:Int = 0;
		for (p in acked) {
			if (p.inFlight) {
				bytesInFlight -= p.size;
				if (!congestion.inRecovery(p.timeSent)) {
					bytes += p.size;
				}
			}
		}
		congestion.onAcked(bytes, inFlightBefore, smoothedRtt, now);
		for (p in acked) {
			if (onAcked != null) {
				onAcked(space, p);
			}
			pool.give(p);
		}
		acked.resize(0);
		if (peerValidatedAddress) {
			ptoCount = 0;
		}
		setLossDetectionTimer(now);
		return true;
	}

	/** Takes out of `log` the packets `frame` acknowledges, oldest first. **/
	@:noCompletion private function __takeAcked(log:QuicSentLog, frame:QuicFrame, out:Array<QuicSentPacket>):Void {
		var ranges:Array<Float> = frame.ackRanges;
		var i:Int = frame.ackRangeCount - 1;
		while (i >= 0) {
			var first:Float = log.first;
			var high:Float = ranges[i * 2];
			var low:Float = ranges[i * 2 + 1];
			i--;
			if (low < first) {
				low = first;
			}
			if (high > first + log.count - 1) {
				high = first + log.count - 1;
			}
			if (high < low) {
				continue;
			}
			var at:Int = Std.int(low - first);
			var end:Int = Std.int(high - first);
			while (at <= end) {
				var p:Null<QuicSentPacket> = log.take(at++);
				if (p != null) {
					out.push(p);
				}
			}
		}
		log.trim();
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

	/** Takes out of `space` the packets now lost, into `__lost`, and sets when the next will be. **/
	@:noCompletion private function __detectLost(space:Int, now:Float):Void {
		__lossTime[space] = 0.0;
		var lost:Array<QuicSentPacket> = __lost;
		lost.resize(0);
		var largest:Float = largestAcked[space];
		if (largest < 0) {
			return;
		}
		var delay:Float = TIME_THRESHOLD * (latestRtt > smoothedRtt ? latestRtt : smoothedRtt);
		if (delay < GRANULARITY) {
			delay = GRANULARITY;
		}
		// Only what is older than the largest acknowledged can be lost, and
		// of that all but the last few is, so this stops early.
		var log:QuicSentLog = sent[space];
		var i:Int = 0;
		while (i < log.count && log.first + i <= largest) {
			var p:Null<QuicSentPacket> = log.at(i);
			if (p == null) {
				i++;
				continue;
			}
			// timeSent + delay, the same sum the loss timer is set to: written as
			// timeSent <= now - delay it can round the other way at that very
			// instant, and the timer would fire and be set again forever.
			if (p.timeSent + delay <= now || largest >= p.packetNumber + PACKET_THRESHOLD) {
				log.take(i);
				lost.push(p);
				if (p.ackEliciting) {
					__ackElicitingInFlight[space]--;
				}
			} else if (__lossTime[space] == 0) {
				__lossTime[space] = p.timeSent + delay;
			}
			i++;
		}
		log.trim();
	}

	/** Settles what `__detectLost` found: the congestion it shows, and their frames. **/
	@:noCompletion private function __settleLost(space:Int, now:Float):Void {
		var lost:Array<QuicSentPacket> = __lost;
		if (lost.length == 0) {
			return;
		}
		var lastLossSent:Float = -1.0;
		for (p in lost) {
			if (p.inFlight) {
				bytesInFlight -= p.size;
				// A probe of the path's MTU is lost for its size, not for congestion (RFC 9000 §14.4).
				if (p.timeSent > lastLossSent && !p.mtuProbe) {
					lastLossSent = p.timeSent;
				}
			}
		}
		if (lastLossSent >= 0) {
			congestion.onLost(lastLossSent, now);
			if (__persistent(lost)) {
				congestion.onPersistentCongestion();
			}
		}
		for (p in lost) {
			if (onLost != null) {
				onLost(space, p);
			}
			pool.give(p);
		}
		lost.resize(0);
	}

	/**
		Whether `lost` shows persistent congestion (RFC 9002 §7.6): every
		packet for three probe timeouts, since the first RTT sample.
	**/
	@:noCompletion private function __persistent(lost:Array<QuicSentPacket>):Bool {
		if (!hasRttSample) {
			return false;
		}
		var duration:Float = (ptoDuration() + maxAckDelay) * PERSISTENT_CONGESTION_THRESHOLD;
		var start:Float = -1.0;
		var next:Float = -1.0;
		for (p in lost) {
			if (p.packetNumber != next && !(p.packetNumber == next + 1 && __isSkipped(next))) {
				// One between this and the last was not lost.
				start = -1.0;
			}
			next = p.packetNumber + 1;
			if (p.mtuProbe) {
				continue;
			}
			if (p.ackEliciting && p.timeSent > __firstRttSampleTime) {
				if (start < 0) {
					start = p.timeSent;
				} else if (p.timeSent - start > duration) {
					return true;
				}
			}
		}
		return false;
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
		// Doubled for each probe unanswered; the idle timeout comes long before 20.
		var backoff:Float = 1 << (ptoCount < 20 ? ptoCount : 20);
		var duration:Float = ptoDuration() * backoff;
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
				d += maxAckDelay * backoff;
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
			__detectLost(space, now);
			__settleLost(space, now);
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
		__drop(space);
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
		__drop(space);
		__ackElicitingInFlight[space] = 0;
		__lossTime[space] = 0.0;
		__lastAckEliciting[space] = 0.0;
		largestAcked[space] = -1.0;
		ptoCount = 0;
		setLossDetectionTimer(now);
	}

	/** Drops what was sent in `space`, which no longer counts as in flight. **/
	@:noCompletion private function __drop(space:Int):Void {
		var log:QuicSentLog = sent[space];
		for (i in 0...log.count) {
			var p:Null<QuicSentPacket> = log.at(i);
			if (p != null && p.inFlight) {
				bytesInFlight -= p.size;
			}
		}
		log.clear();
	}

	/** The peer is at another host now: a fresh congestion window and RTT estimate for the new path (RFC 9000 §9.4). **/
	public function resetPath():Void {
		congestion.reset();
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
}
