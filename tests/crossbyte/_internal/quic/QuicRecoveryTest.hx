package crossbyte._internal.quic;

import utest.Assert;

/**
	Congestion control and loss recovery on a clock of their own: CUBIC's
	curve and its Reno-friendly region (RFC 9438), HyStart++ leaving slow
	start (RFC 9406), the pacer (RFC 9002 §7.7), loss detection over the
	log of sent packets (RFC 9002 §6 and §7.6), and the search for the
	path's MTU (RFC 8899).

	No sockets and no cryptography, so it runs on every target.
**/
class QuicRecoveryTest extends utest.Test {
	static inline var MDS:Int = 1200;

	// ------------------------------------------------------------- window

	public function testTheInitialWindowIsTenPacketsWithinBounds():Void {
		Assert.equals(12000.0, new QuicCongestion(1200).window);
		Assert.equals(14720.0, new QuicCongestion(1500).window);
		// Two packets at least, however large.
		Assert.equals(18000.0, new QuicCongestion(9000).window);
	}

	public function testSlowStartGrowsByWhatIsAcknowledged():Void {
		var cc:QuicCongestion = new QuicCongestion(MDS);
		var before:Float = cc.window;
		cc.onAcked(MDS, Std.int(before), 0.05, 1.0);
		Assert.equals(before + MDS, cc.window);
		Assert.isTrue(cc.inSlowStart);
	}

	public function testAWindowNotInUseDoesNotGrow():Void {
		var cc:QuicCongestion = new QuicCongestion(MDS);
		var before:Float = cc.window;
		for (i in 0...100) {
			// Two packets in flight of ten allowed: the sender, not the window, is the limit.
			cc.onAcked(MDS, 2 * MDS, 0.05, 1.0 + i * 0.01);
		}
		Assert.equals(before, cc.window);
	}

	public function testALossTakesThirtyPercentOnceARoundTrip():Void {
		var cc:QuicCongestion = grown(100);
		var before:Float = cc.window;
		cc.onLost(1.5, 2.0);
		Assert.floatEquals(before * QuicCongestion.BETA, cc.window);
		Assert.floatEquals(cc.window, cc.slowStartThreshold);
		Assert.isFalse(cc.inSlowStart);
		// Sent before that loss was noticed: the same congestion, no second cut.
		Assert.isTrue(cc.inRecovery(1.9));
		cc.onLost(1.9, 2.05);
		Assert.floatEquals(before * QuicCongestion.BETA, cc.window);
		// Sent after it: new congestion.
		Assert.isFalse(cc.inRecovery(2.1));
		cc.onLost(2.1, 2.2);
		Assert.floatEquals(before * QuicCongestion.BETA * QuicCongestion.BETA, cc.window);
	}

	public function testFastConvergenceGivesWayBelowTheLastPlateau():Void {
		var cc:QuicCongestion = grown(100);
		cc.onLost(1.0, 1.0);
		Assert.floatEquals(100.0 * MDS, @:privateAccess cc.__wMax);
		// A loss again short of the plateau: the next one is set lower still.
		var at:Float = cc.window;
		cc.onLost(2.0, 2.0);
		Assert.floatEquals(at * (1 + QuicCongestion.BETA) / 2, @:privateAccess cc.__wMax);
	}

	public function testTheWindowNeverFallsBelowTwoPackets():Void {
		var cc:QuicCongestion = grown(100);
		for (i in 0...50) {
			cc.onLost(i + 0.5, i + 1.0);
		}
		Assert.equals(cc.minimumWindow(), cc.window);
		Assert.equals(2.0 * MDS, cc.window);
	}

	public function testPersistentCongestionStartsFromTheLeast():Void {
		var cc:QuicCongestion = grown(100);
		cc.onLost(1.0, 1.0);
		cc.onPersistentCongestion();
		Assert.equals(cc.minimumWindow(), cc.window);
		Assert.isFalse(cc.inRecovery(0.5), "what follows starts afresh");
	}

	public function testCubicGrowsBackToThePlateauAndPastIt():Void {
		// A long path, where CUBIC and not Reno sets the pace.
		var rtt:Float = 0.1;
		var cc:QuicCongestion = grown(100);
		var plateau:Float = cc.window;
		var clock:Clock = new Clock(10.0);
		cc.onLost(clock.now - 0.01, clock.now);
		var start:Float = clock.now;
		// RFC 9438 §4.2: K = cbrt(W_max (1 - beta) / C), in packets and seconds.
		var k:Float = Math.pow(100 * (1 - QuicCongestion.BETA) / QuicCongestion.C, 1 / 3);

		var afterLoss:Float = cc.window;
		while (clock.now - start < 1.0) {
			windowLimitedRound(cc, rtt, clock);
		}
		var firstSecond:Float = cc.window - afterLoss;
		while (clock.now - start < k - 0.5) {
			windowLimitedRound(cc, rtt, clock);
		}
		var nearK:Float = cc.window;
		while (clock.now - start < k) {
			windowLimitedRound(cc, rtt, clock);
		}
		Assert.isTrue(Math.abs(cc.window - plateau) < plateau * 0.03, 'at K: ${cc.window} against the plateau $plateau');
		while (clock.now - start < k + 0.5) {
			windowLimitedRound(cc, rtt, clock);
		}
		var aroundK:Float = cc.window - nearK;
		Assert.isTrue(aroundK < firstSecond / 10, 'flat about the plateau: $aroundK there, $firstSecond in the first second');
		while (clock.now - start < k + 2) {
			windowLimitedRound(cc, rtt, clock);
		}
		Assert.isTrue(cc.window > plateau * 1.02, 'probing past the plateau: ${cc.window}');
	}

	public function testOnAShortPathTheWindowGrowsAsRenosWould():Void {
		// One ms: CUBIC's curve is all but flat across a round trip, Reno is not.
		var rtt:Float = 0.001;
		var cc:QuicCongestion = grown(100);
		var clock:Clock = new Clock(10.0);
		cc.onLost(clock.now - 0.0005, clock.now);
		var afterLoss:Float = cc.window;
		for (_ in 0...20) {
			windowLimitedRound(cc, rtt, clock);
		}
		// RFC 9438 §4.3: alpha = 3 (1 - beta) / (1 + beta) packets a round trip.
		var alpha:Float = 3 * (1 - QuicCongestion.BETA) / (1 + QuicCongestion.BETA);
		var expected:Float = afterLoss + 20 * alpha * MDS;
		Assert.isTrue(Math.abs(cc.window - expected) < MDS, 'Reno-friendly: ${cc.window} against $expected');
	}

	public function testTimeTheWindowWentUnusedIsNoTimeToHaveGrownIn():Void {
		var rtt:Float = 0.1;
		var busy:QuicCongestion = grown(100);
		var idle:QuicCongestion = grown(100);
		var busyClock:Clock = new Clock(10.0);
		var idleClock:Clock = new Clock(10.0);
		busy.onLost(9.99, 10.0);
		idle.onLost(9.99, 10.0);
		for (_ in 0...10) {
			windowLimitedRound(busy, rtt, busyClock);
		}
		for (_ in 0...5) {
			windowLimitedRound(idle, rtt, idleClock);
		}
		var paused:Float = idle.window;
		for (_ in 0...10) {
			// A second of acknowledgements with the window mostly empty.
			idle.onAcked(MDS, 2 * MDS, rtt, idleClock.now);
			idleClock.now += rtt;
		}
		Assert.equals(paused, idle.window, "no growth while unused");
		for (_ in 0...5) {
			windowLimitedRound(idle, rtt, idleClock);
		}
		Assert.isTrue(Math.abs(idle.window - busy.window) < busy.window * 0.01, 'as if never idle: ${idle.window} against ${busy.window}');
	}

	// ---------------------------------------------------------- HyStart++

	public function testHyStartLeavesSlowStartWhenTheRoundTripGrows():Void {
		var cc:QuicCongestion = new QuicCongestion(MDS);
		var path:SlowStartPath = new SlowStartPath(cc);
		for (_ in 0...3) {
			path.round(0.050);
		}
		Assert.equals(1.0 * MDS, path.lastGrowth, "slow start: a packet for a packet");
		// RFC 9406 §4.2: up by at least max(4 ms, min(last / 8, 16 ms)), 6.25 ms here.
		path.round(0.060);
		path.round(0.060);
		Assert.equals(MDS / 4.0, path.lastGrowth, "conservative slow start: a quarter");
		Assert.isTrue(cc.inSlowStart);
		path.round(0.060);
		path.round(0.060);
		Assert.isTrue(cc.inSlowStart, "five rounds of it first");
		for (_ in 0...3) {
			path.round(0.060);
		}
		Assert.isFalse(cc.inSlowStart, "then congestion avoidance, without a loss");
		// Set where the window was then, not cut: it has grown a little since.
		Assert.isTrue(cc.slowStartThreshold <= cc.window && cc.slowStartThreshold > cc.window * 0.95, 'threshold ${cc.slowStartThreshold}, window ${cc.window}');
	}

	public function testHyStartGoesBackToSlowStartWhenTheRiseWasNoQueue():Void {
		var cc:QuicCongestion = new QuicCongestion(MDS);
		var path:SlowStartPath = new SlowStartPath(cc);
		for (_ in 0...3) {
			path.round(0.050);
		}
		path.round(0.060);
		path.round(0.060);
		Assert.equals(MDS / 4.0, path.lastGrowth);
		// Below where the rise was seen: it was noise, not a queue.
		path.round(0.045);
		Assert.equals(1.0 * MDS, path.lastGrowth);
		for (_ in 0...6) {
			path.round(0.045);
		}
		Assert.isTrue(cc.inSlowStart);
		Assert.equals(Math.POSITIVE_INFINITY, cc.slowStartThreshold);
	}

	public function testHyStartRunsOnlyInTheFirstSlowStart():Void {
		var cc:QuicCongestion = grown(20);
		cc.onLost(1.0, 1.0);
		var path:SlowStartPath = new SlowStartPath(cc);
		path.round(0.050);
		path.round(0.050);
		path.round(0.100);
		Assert.isFalse(@:privateAccess cc.__cssRounds >= 0, "after a loss the threshold is known");
	}

	// ------------------------------------------------------------- pacing

	public function testNothingIsPacedBeforeThereIsAnRtt():Void {
		var cc:QuicCongestion = new QuicCongestion(MDS);
		for (_ in 0...100) {
			Assert.equals(5.0, cc.sendTime(MDS, 0.0, 5.0));
			cc.onSent(MDS);
		}
	}

	public function testAPacedSenderBurstsThenKeepsToTheRate():Void {
		var rtt:Float = 0.02;
		var cc:QuicCongestion = new QuicCongestion(MDS);
		cc.onLost(0.0, 0.0);
		var now:Float = 1.0;
		var burst:Int = 0;
		while (burst < 100 && cc.sendTime(MDS, rtt, now) <= now) {
			cc.onSent(MDS);
			burst++;
		}
		Assert.equals(QuicCongestion.BURST, burst);
		var start:Float = now;
		var bytes:Float = 0.0;
		while (true) {
			var at:Float = cc.sendTime(MDS, rtt, now);
			if (at > now) {
				now = at;
			}
			if (now >= start + 1.0) {
				break;
			}
			cc.onSent(MDS);
			bytes += MDS;
		}
		// RFC 9002 §7.7: a little over a window a round trip, 1.25 of it here.
		var rate:Float = 1.25 * cc.window / rtt;
		Assert.isTrue(Math.abs(bytes - rate) < rate * 0.05, 'paced at $bytes B/s against $rate');
	}

	public function testAQuietSenderSavesUpOnlyABurst():Void {
		var rtt:Float = 0.02;
		var cc:QuicCongestion = new QuicCongestion(MDS);
		cc.onLost(0.0, 0.0);
		Assert.equals(1.0, cc.sendTime(MDS, rtt, 1.0));
		cc.onSent(MDS);
		var now:Float = 2.0;
		var sent:Int = 0;
		while (sent < 100 && cc.sendTime(MDS, rtt, now) <= now) {
			cc.onSent(MDS);
			sent++;
		}
		Assert.equals(QuicCongestion.BURST, sent);
	}

	public function testAHeldSenderIsOwedWhatALateTimerMissed():Void {
		var rtt:Float = 0.1;
		var cc:QuicCongestion = grown(100);
		cc.onLost(0.0, 0.0);
		var now:Float = 1.0;
		var at:Float = now;
		while ((at = cc.sendTime(MDS, rtt, now)) <= now) {
			cc.onSent(MDS);
		}
		// Woken 20 ms after it asked to be.
		now = at + 0.02;
		var sent:Int = 0;
		while (sent < 1000 && cc.sendTime(MDS, rtt, now) <= now) {
			cc.onSent(MDS);
			sent++;
		}
		Assert.isTrue(sent > QuicCongestion.BURST, 'caught up: $sent packets');
		Assert.isTrue(sent * MDS <= cc.window + MDS, 'but no more than a window: $sent packets');
	}

	// ------------------------------------------------------- loss recovery

	public function testAnAckSettlesWhatItNamesAndShowsWhatIsLost():Void {
		var r:QuicRecovery = recovery();
		var acked:Array<Float> = [];
		var lost:Array<Float> = [];
		r.onAcked = (_, p) -> acked.push(p.packetNumber);
		r.onLost = (_, p) -> lost.push(p.packetNumber);
		for (pn in 0...100) {
			sendOne(r, pn, 1.0 + pn * 0.0001);
		}
		Assert.equals(100 * MDS, r.bytesInFlight);
		Assert.isTrue(r.onAckReceived(2, ack([99, 90, 60, 50]), 0.0, 100, 1.05));
		Assert.equals(21, acked.length);
		Assert.equals(50.0, acked[0]);
		Assert.equals(99.0, acked[20]);
		// Three or more below the largest acknowledged: lost, oldest first.
		Assert.equals(79, lost.length);
		Assert.equals(0.0, lost[0]);
		Assert.equals(89.0, lost[78]);
		Assert.equals(0, r.bytesInFlight);
		Assert.equals(0, r.sent[2].count);
		Assert.floatEquals(1.05 - (1.0 + 99 * 0.0001), r.latestRtt);

		// The same again settles nothing twice.
		Assert.isTrue(r.onAckReceived(2, ack([99, 0]), 0.0, 100, 1.06));
		Assert.equals(21, acked.length);
		Assert.equals(79, lost.length);
		// Nor can a peer acknowledge what was never sent.
		Assert.isFalse(r.onAckReceived(2, ack([100, 100]), 0.0, 100, 1.07));
	}

	public function testTheLastFewAreLostByTimeAtTheTimeTheTimerNames():Void {
		var r:QuicRecovery = recovery();
		var lost:Array<Float> = [];
		r.onLost = (_, p) -> lost.push(p.packetNumber);
		for (pn in 0...10) {
			sendOne(r, pn, 1.0 + pn * 0.001);
		}
		r.onAckReceived(2, ack([9, 9]), 0.0, 10, 1.05);
		Assert.equals(7, lost.length, "0 to 6 by the packet threshold");
		// 7 and 8 wait out 9/8 of an RTT from when they went.
		var delay:Float = QuicRecovery.TIME_THRESHOLD * r.latestRtt;
		Assert.equals((1.0 + 7 * 0.001) + delay, r.lossDetectionTimer);
		Assert.equals(-1, r.onTimeout(r.lossDetectionTimer), "a loss, not a probe");
		Assert.equals(8, lost.length);
		Assert.equals(-1, r.onTimeout(r.lossDetectionTimer));
		Assert.equals(9, lost.length);
		Assert.equals(8.0, lost[8]);
		Assert.equals(0.0, r.lossDetectionTimer, "nothing left to wait for");
		Assert.equals(0, r.bytesInFlight);
	}

	public function testLosingEverythingForThreeProbeTimeoutsIsPersistentCongestion():Void {
		var r:QuicRecovery = recovery();
		sendOne(r, 0, 1.0);
		r.onAckReceived(2, ack([0, 0]), 0.0, 1, 1.1);
		// Two seconds of packets, then one that gets through.
		for (pn in 1...22) {
			sendOne(r, pn, 1.1 + pn * 0.1);
		}
		r.onAckReceived(2, ack([21, 21]), 0.0, 22, 3.4);
		// The least, and then the one that got through: persistent congestion
		// ends the recovery period, so it counts (RFC 9002 §B.8).
		Assert.equals(r.congestion.minimumWindow() + MDS, r.congestion.window);
	}

	public function testOneAcknowledgedAmongTheLostBreaksTheRun():Void {
		var r:QuicRecovery = recovery();
		sendOne(r, 0, 1.0);
		r.onAckReceived(2, ack([0, 0]), 0.0, 1, 1.1);
		for (pn in 1...22) {
			sendOne(r, pn, 1.1 + pn * 0.1);
		}
		var before:Float = r.congestion.window;
		// 7 and 14 arrived: no run of losses is three probe timeouts long.
		r.onAckReceived(2, ack([21, 21, 14, 14, 7, 7]), 0.0, 22, 3.4);
		Assert.floatEquals(before * QuicCongestion.BETA, r.congestion.window);
	}

	public function testAnAckOfAPacketNumberLeftOutIsALie():Void {
		var r:QuicRecovery = recovery();
		for (pn in 0...5) {
			sendOne(r, pn, 1.0 + pn * 0.001);
		}
		r.skip(2, 5);
		for (pn in 6...10) {
			sendOne(r, pn, 1.0 + pn * 0.001);
		}
		Assert.equals(10, r.sent[2].count, "a hole where 5 would be");
		Assert.isFalse(r.onAckReceived(2, ack([9, 0]), 0.0, 10, 1.05), "5 was never sent");
		Assert.isTrue(r.onAckReceived(2, ack([9, 6, 4, 0]), 0.0, 10, 1.05));
		Assert.equals(0, r.bytesInFlight);
		Assert.equals(0, r.sent[2].count);
	}

	public function testAPacketNumberLeftOutDoesNotBreakARunOfLosses():Void {
		var r:QuicRecovery = recovery();
		sendOne(r, 0, 1.0);
		r.onAckReceived(2, ack([0, 0]), 0.0, 1, 1.1);
		for (pn in 1...11) {
			sendOne(r, pn, 1.1 + pn * 0.1);
		}
		r.skip(2, 11);
		for (pn in 12...23) {
			sendOne(r, pn, 1.1 + (pn - 1) * 0.1);
		}
		r.onAckReceived(2, ack([22, 22]), 0.0, 23, 3.4);
		Assert.equals(r.congestion.minimumWindow() + MDS, r.congestion.window, "persistent congestion, across the hole");
	}

	public function testALostMtuProbeIsNoCongestion():Void {
		var r:QuicRecovery = recovery();
		var lost:Array<Float> = [];
		r.onLost = (_, p) -> lost.push(p.packetNumber);
		sendOne(r, 0, 1.0);
		var probe:QuicSentPacket = r.pool.take(1, 1.001);
		probe.size = 1452;
		probe.ackEliciting = true;
		probe.inFlight = true;
		probe.mtuProbe = true;
		r.onPacketSent(2, probe, 1.001);
		for (pn in 2...6) {
			sendOne(r, pn, 1.0 + pn * 0.001);
		}
		var before:Float = r.congestion.window;
		r.onAckReceived(2, ack([5, 2, 0, 0]), 0.0, 6, 1.05);
		Assert.equals(1, lost.length);
		Assert.equals(1.0, lost[0]);
		Assert.isTrue(r.congestion.window > before, "still slow starting, not cut");
		Assert.equals(Math.POSITIVE_INFINITY, r.congestion.slowStartThreshold);
		Assert.equals(0, r.bytesInFlight);
	}

	// ------------------------------------------------------------ path MTU

	public function testAPathMtuSearchEndsWithinAStepOfWhatThePathCarries():Void {
		for (path in [1200, 1219, 1250, 1280, 1350, 1400, 1451, 1452, 1500, 9000]) {
			var mtu:QuicPathMtu = new QuicPathMtu();
			mtu.start(1452, 0.0);
			var probes:Int = 0;
			var size:Int;
			while ((size = mtu.probeSize(1.0)) > 0 && probes < 100) {
				probes++;
				if (size <= path) {
					mtu.onProbeAcked(size, 1.0);
				} else {
					mtu.onProbeLost(size, 1.0);
				}
			}
			var most:Int = path < 1452 ? path : 1452;
			Assert.isTrue(mtu.size <= most && most - mtu.size < 20, 'path $path: found ${mtu.size}');
			Assert.isFalse(mtu.searching, 'path $path');
			// The ceiling first: a 1500-byte path takes one probe.
			if (path >= 1452) {
				Assert.equals(1, probes, 'path $path');
			} else {
				Assert.isTrue(probes <= 30, 'path $path: $probes probes');
			}
		}
	}

	public function testAPathMtuSearchStartsAgainTenMinutesOn():Void {
		var mtu:QuicPathMtu = new QuicPathMtu();
		mtu.start(1452, 0.0);
		var size:Int = mtu.probeSize(0.0);
		for (_ in 0...3) {
			mtu.onProbeLost(size, 0.0);
			size = mtu.probeSize(0.0);
		}
		while (size > 0) {
			if (size <= 1400) {
				mtu.onProbeAcked(size, 1.0);
			} else {
				mtu.onProbeLost(size, 1.0);
			}
			size = mtu.probeSize(1.0);
		}
		Assert.isFalse(mtu.searching);
		Assert.equals(0, mtu.probeSize(500.0));
		// The path may carry more by now: the ceiling again.
		Assert.equals(1452, mtu.probeSize(602.0));
	}

	public function testRunsOfLostLargePacketsAreABlackHole():Void {
		var mtu:QuicPathMtu = grownMtu();
		var pn:Float = 100;
		for (_ in 0...4) {
			mtu.onLost(pn, 1452);
			mtu.onLost(pn + 1, 1452);
			// A small one between the runs got through.
			mtu.onAcked(pn + 2, 60);
			pn += 3;
		}
		Assert.isTrue(mtu.blackHole);
		mtu.onBlackHole(10.0);
		Assert.equals(mtu.base, mtu.size);
		Assert.isFalse(mtu.blackHole);
		Assert.isTrue(mtu.searching, "and a search below the size that failed");
		Assert.isTrue(mtu.probeSize(10.0) < 1452);
	}

	public function testLossesWithLargePacketsGettingThroughAreNoBlackHole():Void {
		var mtu:QuicPathMtu = grownMtu();
		var pn:Float = 100;
		for (_ in 0...10) {
			mtu.onLost(pn, 1452);
			mtu.onAcked(pn + 1, 1452);
			pn += 2;
		}
		Assert.isFalse(mtu.blackHole, "congestion: as large got through after each");
		// A run with a small packet lost in it is congestion too.
		for (_ in 0...10) {
			mtu.onLost(pn, 1452);
			mtu.onLost(pn + 1, 300);
			mtu.onAcked(pn + 2, 60);
			pn += 3;
		}
		Assert.isFalse(mtu.blackHole);
		// But packets smaller than the lost ones arriving prove nothing of them.
		for (_ in 0...4) {
			mtu.onLost(pn, 1452);
			mtu.onAcked(pn + 1, 1300);
			pn += 2;
		}
		Assert.isTrue(mtu.blackHole);
	}

	// ------------------------------------------------------------ helpers

	/** Path MTU discovery that has found 1452. **/
	static function grownMtu():QuicPathMtu {
		var mtu:QuicPathMtu = new QuicPathMtu();
		mtu.start(1452, 0.0);
		mtu.onProbeAcked(mtu.probeSize(0.0), 0.0);
		Assert.equals(1452, mtu.size);
		return mtu;
	}

	/** A controller out of slow start's first steps, at `packets` packets. **/
	static function grown(packets:Int):QuicCongestion {
		var cc:QuicCongestion = new QuicCongestion(MDS);
		while (cc.window < packets * MDS) {
			cc.onAcked(MDS, Std.int(cc.window), 0.05, 0.5);
		}
		return cc;
	}

	/** A round trip of acknowledgements for a full window, a packet each, spread across it. **/
	static function windowLimitedRound(cc:QuicCongestion, rtt:Float, clock:Clock):Void {
		var n:Int = Std.int(cc.window / MDS);
		for (i in 0...n) {
			cc.onAcked(MDS, Std.int(cc.window), rtt, clock.now + rtt * i / n);
		}
		clock.now += rtt;
	}

	static function recovery():QuicRecovery {
		var r:QuicRecovery = new QuicRecovery(MDS);
		r.peerValidatedAddress = true;
		r.handshakeConfirmed = true;
		return r;
	}

	static function sendOne(r:QuicRecovery, pn:Int, now:Float):Void {
		var p:QuicSentPacket = r.pool.take(pn, now);
		p.size = MDS;
		p.ackEliciting = true;
		p.inFlight = true;
		r.onPacketSent(2, p, now);
	}

	/** An ACK frame of `ranges`, each a largest and a smallest, highest first. **/
	static function ack(ranges:Array<Float>):QuicFrame {
		var frame:QuicFrame = new QuicFrame();
		frame.largestAcknowledged = ranges[0];
		frame.ackRanges = ranges;
		frame.ackRangeCount = ranges.length >> 1;
		return frame;
	}
}

private class Clock {
	public var now:Float;

	public function new(now:Float) {
		this.now = now;
	}
}

/**
	A sender in slow start, one round trip at a time: every packet of the
	last round is acknowledged, each with the round's RTT, and each lets one
	more go, or two when the window grew a packet.
**/
private class SlowStartPath {
	public var lastGrowth(default, null):Float = 0.0;

	final __cc:QuicCongestion;
	var __next:Float = 10.0;
	var __acked:Float = -1.0;
	var __now:Float = 1.0;

	public function new(cc:QuicCongestion) {
		__cc = cc;
	}

	public function round(rtt:Float):Void {
		var end:Float = __next;
		var growth:Float = 0.0;
		while (__acked + 1 < end) {
			__acked++;
			var before:Float = __cc.window;
			// In the order QuicRecovery calls them.
			__cc.onRtt(rtt, __acked, __next);
			__cc.onAcked(1200, Std.int(__cc.window), rtt, __now);
			lastGrowth = __cc.window - before;
			growth += lastGrowth;
			__next += 1;
			if (growth >= 1200) {
				growth -= 1200;
				__next += 1;
			}
		}
		__now += rtt;
	}
}
