package crossbyte.rpc;

import crossbyte.io.ByteArray;
import crossbyte.io.ByteArrayInput;
import crossbyte.net.INetConnection;
import crossbyte.net.Protocol;
import crossbyte.net.Reason;
import crossbyte.net.Transport;
import crossbyte.rpc._internal.RPCPendingCalls;
import utest.Assert;

/**
 * Robustness coverage for RPC request-id generation and pending-response cleanup.
 *
 * These tests hold two guarantees:
 *  - the request-id generator never hands back the reserved single-slot id nor
 *    an id already tracked in the overflow map;
 *  - outstanding `RPCResponse` objects are rejected (not orphaned) when the
 *    owning session/commands surface is torn down.
 */
@:access(crossbyte.rpc.RPCCommands)
@:access(crossbyte.rpc.RPCSession)
@:access(crossbyte.rpc.RPCResponse)
@:access(crossbyte.core.CrossByte)
class RPCRobustnessTest extends utest.Test {
	// ---- request-id generation (RPCCommands) ----

	public function testNextRequestIdSkipsReservedSingleSlotId():Void {
		var commands = new RobustCommands();
		// Reserve the id that the seed is about to land on.
		commands.__requestIdSeed = 4;
		commands.__pendingResponseId = 5;

		var id = commands.__nextRequestId();

		Assert.notEquals(5, id);
		Assert.equals(6, id);
	}

	public function testNextRequestIdSkipsIdsAlreadyInPendingMap():Void {
		var commands = new RobustCommands();
		commands.__requestIdSeed = 9;
		commands.__pendingResponseId = 0;
		commands.__pendingResponses = new RPCPendingCalls();
		commands.__pendingResponses.put(10, new RPCResponse<Dynamic>(10, 1));
		commands.__pendingResponses.put(11, new RPCResponse<Dynamic>(11, 1));

		var id = commands.__nextRequestId();

		Assert.isFalse(commands.__pendingResponses.has(id));
		Assert.equals(12, id);
	}

	public function testNextRequestIdWrapsPastZeroOnOverflow():Void {
		var commands = new RobustCommands();
		// Force the seed to overflow into the negative range on the next increment.
		commands.__requestIdSeed = 0x7FFFFFFF;
		commands.__pendingResponseId = 0;

		var id = commands.__nextRequestId();

		Assert.isTrue(id > 0);
		Assert.equals(1, id);
	}

	public function testNextRequestIdNeverReturnsReservedAcrossManyDraws():Void {
		var commands = new RobustCommands();
		commands.__requestIdSeed = 0;
		commands.__pendingResponseId = 3;

		for (i in 0...10) {
			var id = commands.__nextRequestId();
			Assert.notEquals(3, id);
			Assert.isTrue(id > 0);
		}
	}

	// ---- pending-response cleanup (RPCCommands) ----

	public function testCommandsFailAllRejectsSingleSlotPending():Void {
		var commands = new RobustCommands();
		var response = new RPCResponse<Dynamic>(1, 1);
		commands.__pendingResponseId = 1;
		commands.__pendingResponse = response;

		commands.__failAllPending("gone");

		Assert.isTrue(response.completed);
		Assert.isFalse(response.succeeded);
		Assert.equals("gone", response.error);
		Assert.isNull(commands.__pendingResponse);
		Assert.equals(0, commands.__pendingResponseId);
	}

	public function testCommandsFailAllRejectsOverflowMapPending():Void {
		var commands = new RobustCommands();
		var slot = new RPCResponse<Dynamic>(1, 1);
		var extraA = new RPCResponse<Dynamic>(2, 1);
		var extraB = new RPCResponse<Dynamic>(3, 1);
		commands.__pendingResponseId = 1;
		commands.__pendingResponse = slot;
		commands.__pendingResponses = new RPCPendingCalls();
		commands.__pendingResponses.put(2, extraA);
		commands.__pendingResponses.put(3, extraB);

		commands.__failAllPending("session stopped");

		Assert.isTrue(slot.completed);
		Assert.isTrue(extraA.completed);
		Assert.isTrue(extraB.completed);
		Assert.isFalse(extraA.succeeded);
		Assert.isFalse(extraB.succeeded);
		Assert.equals("session stopped", extraA.error);
		Assert.isNull(commands.__pendingResponses);
	}

	public function testCommandsFailAllWithNothingPendingIsNoOp():Void {
		var commands = new RobustCommands();

		// Should not throw with no pending responses.
		commands.__failAllPending("nothing");

		Assert.isNull(commands.__pendingResponse);
		Assert.isNull(commands.__pendingResponses);
	}

	// ---- runtime request-id generation (RPCSession) ----

	public function testRuntimeNextRequestIdSkipsReservedSingleSlotId():Void {
		var session = new RPCSession(new StubConnection());
		session.__runtimeRequestIdSeed = 7;
		session.__runtimePendingResponseId = 8;

		var id = session.__nextRuntimeRequestId();

		Assert.notEquals(8, id);
		Assert.equals(9, id);
	}

	public function testRuntimeNextRequestIdSkipsIdsAlreadyInPendingMap():Void {
		var session = new RPCSession(new StubConnection());
		session.__runtimeRequestIdSeed = 20;
		session.__runtimePendingResponseId = 0;
		session.__runtimePendingResponses = new RPCPendingCalls();
		session.__runtimePendingResponses.put(21, new RPCResponse<Dynamic>(21, 1));

		var id = session.__nextRuntimeRequestId();

		Assert.isFalse(session.__runtimePendingResponses.has(id));
		Assert.equals(22, id);
	}

	public function testRuntimeNextRequestIdWrapsPastZeroOnOverflow():Void {
		var session = new RPCSession(new StubConnection());
		// On JavaScript an Int is a double, so this increment wraps only if
		// the generator truncates it to 32 bits.
		session.__runtimeRequestIdSeed = 0x7FFFFFFF;
		session.__runtimePendingResponseId = 0;

		var id = session.__nextRuntimeRequestId();

		Assert.equals(1, id);
	}

	// ---- pending-response cleanup (RPCSession) ----

	public function testSessionFailAllRejectsRuntimePending():Void {
		var session = new RPCSession(new StubConnection());
		var response = new RPCResponse<Dynamic>(1, 1);
		session.__runtimePendingResponseId = 1;
		session.__runtimePendingResponse = response;

		session.__failAllPending("connection closed");

		Assert.isTrue(response.completed);
		Assert.isFalse(response.succeeded);
		Assert.equals("connection closed", response.error);
		Assert.isNull(session.__runtimePendingResponse);
	}

	public function testSessionFailAllRejectsBothLanes():Void {
		var commands = new RobustCommands();
		var session = new RPCSession<RobustCommands>(new StubConnection(), commands);

		var compiled = new RPCResponse<Dynamic>(1, 1);
		commands.__pendingResponseId = 1;
		commands.__pendingResponse = compiled;

		var runtime = new RPCResponse<Dynamic>(2, 1);
		session.__runtimePendingResponseId = 2;
		session.__runtimePendingResponse = runtime;

		session.__failAllPending("teardown");

		Assert.isTrue(compiled.completed);
		Assert.isTrue(runtime.completed);
		Assert.isFalse(compiled.succeeded);
		Assert.isFalse(runtime.succeeded);
	}

	public function testStopRejectsPendingRuntimeResponse():Void {
		var session = new RPCSession(new StubConnection());
		var response = new RPCResponse<Dynamic>(1, 1);
		session.__runtimePendingResponseId = 1;
		session.__runtimePendingResponse = response;

		session.stop();

		Assert.isTrue(response.completed);
		Assert.isFalse(response.succeeded);
		Assert.notNull(response.error);
		Assert.isNull(session.__runtimePendingResponse);
	}

	/**
		What `stop()` says it does: the calls waiting fail, on both lanes,
		saying the session stopped; an answer arriving for one afterwards is
		dropped; and the session, and its connection, carry on: a call made
		after it is answered as ever.
	**/
	public function testStopFailsTheCallsWaitingAndLeavesTheSessionUsable():Void {
		var link = LinkedConnection.pair();
		link.client.bufferInbound = true;
		var commands = new RobustCommands();
		var client = new RPCSession<RobustCommands>(link.client, commands);
		var server = new RPCSession(link.server, null, new RobustHandler());
		server.register(50, args -> "runtime");

		var compiled = commands.getName(1);
		var runtime:RPCResponse<Dynamic> = client.request(50, []);
		Assert.isFalse(compiled.completed, "an answer arrived before it was let through");

		client.stop();
		Assert.equals("RPC session stopped", compiled.error);
		Assert.equals("RPC session stopped", runtime.error);

		// Their answers come now, and find nobody waiting.
		link.client.flushBufferedReads();
		Assert.isFalse(compiled.succeeded);
		Assert.isFalse(runtime.succeeded);

		link.client.bufferInbound = false;
		var after = commands.getName(2);
		Assert.isTrue(link.client.open, "stop() closed the connection");
		Assert.equals("name-2", after.result);
	}

	// ---- the connection ending ----

	public function testACallWaitingWhenItsConnectionClosesFails():Void {
		// A call waiting on an answer fails when the connection closes on its
		// own, not only on stop(), a heartbeat timeout or an unreadable frame;
		// otherwise it would wait for good.
		var link = LinkedConnection.pair();
		var commands = new RobustCommands();
		var session = new RPCSession<RobustCommands>(link.client, commands);
		// Nobody is on the other end to answer either of these.
		var compiled = commands.getName(1);
		var runtime:RPCResponse<Dynamic> = session.request(77, [1]);

		link.client.close();

		Assert.isTrue(compiled.completed);
		Assert.isFalse(compiled.succeeded);
		Assert.stringContains("RPC connection closed", compiled.error);
		Assert.isTrue(runtime.completed);
		Assert.isFalse(runtime.succeeded);
		Assert.stringContains("RPC connection closed", runtime.error);
	}

	public function testACallFailedByItsConnectionEndingCarriesTheReason():Void {
		// It fails with a cause as well as a message, so a caller (a gateway)
		// can tell a connection gone from a peer refusing.
		var link = LinkedConnection.pair();
		var commands = new RobustCommands();
		var session = new RPCSession<RobustCommands>(link.client, commands);
		var compiled = commands.getName(1);
		var runtime:RPCResponse<Dynamic> = session.request(77, [1]);

		link.client.close();

		Assert.isTrue(Type.enumEq(Reason.Closed, compiled.cause), "no Reason: " + compiled.cause);
		Assert.isTrue(Type.enumEq(Reason.Closed, runtime.cause), "no Reason: " + runtime.cause);
	}

	public function testTheApplicationsOnCloseRunsBesideTheSessions():Void {
		// The session is told without taking the application's callback,
		// whether that was set before the session or after it.
		var before = LinkedConnection.pair();
		var closedBefore = false;
		before.client.onClose = _ -> closedBefore = true;
		var first = new RPCSession<RobustCommands>(before.client, new RobustCommands());
		var firstWaiting = first.commands.getName(1);
		before.client.close();
		Assert.isTrue(closedBefore, "onClose set before the session did not run");
		Assert.isTrue(firstWaiting.completed);

		var after = LinkedConnection.pair();
		var second = new RPCSession<RobustCommands>(after.client, new RobustCommands());
		var closedAfter = false;
		second.connection.onClose = _ -> closedAfter = true;
		var secondWaiting = second.commands.getName(1);
		after.client.close();
		Assert.isTrue(closedAfter, "onClose set after the session did not run");
		Assert.isTrue(secondWaiting.completed);
	}

	// ---- heartbeat teardown ----

	public function testAHeartbeatThatWasTheFirstTimerStillStops():Void {
		// A fresh runtime hands out timer handle 0 first. Taking 0 to mean "no
		// heartbeat" would leave that one running after stop(), pinging a
		// connection that had closed.
		var runtime = new crossbyte.core.CrossByte(false, DEFAULT, true);
		var session = new RPCSession(LinkedConnection.pair().client, new RobustCommands());
		session.start();
		Assert.equals(0, session.__heartbeatTimerHandle);

		session.stop();

		Assert.isFalse(session.__hasHeartbeat);
		Assert.isFalse(crossbyte.Timer.clear(0));
		runtime.exit();
	}

	// ---- whether the runtime lane reads: counted, not asked of the maps ----

	/**
		A session reads while it has a runtime handler, and stops with the
		last: counted as they come and go, rather than by asking the map
		whether it is empty, which would copy it on every call on the runtime lane.
	**/
	public function testRuntimeHandlersKeepTheSessionReadingUntilTheLastGoes():Void {
		var connection = new StubConnection();
		var session = new RPCSession(connection);
		session.register(1, args -> null);
		session.register(2, args -> null);
		session.register(2, args -> "again");
		Assert.isTrue(connection.readEnabled);

		Assert.isTrue(session.deregister(1));
		Assert.isTrue(connection.readEnabled, "one handler left, and the session stopped reading");
		Assert.isTrue(session.deregister(2));
		Assert.isFalse(connection.readEnabled, "no handler left, and the session still reads");
		Assert.isFalse(session.deregister(2));
		Assert.equals(0, session.__runtimeHandlerCount);
	}

	/** A session reads while a call of its own waits for an answer, and stops with the last answered. **/
	public function testRuntimeCallsWaitingKeepTheSessionReading():Void {
		var connection = new StubConnection();
		var session = new RPCSession(connection);
		var calls = [for (op in 1...5) session.request(op, [])];
		Assert.isTrue(connection.readEnabled);

		// The first waits in the single slot and the rest in the map; the
		// slot answered first, then the map's, the last of them in between.
		for (i in [0, 3, 1, 2]) {
			Assert.isTrue(connection.readEnabled, 'a call still waits, and the session stopped reading ($i)');
			Assert.notNull(session.__takeRuntimeResponse(calls[i].requestId));
		}
		Assert.isFalse(connection.readEnabled, "every call answered, and the session still reads");
		Assert.equals(0, session.__runtimePendingCount);

		// Failing every call clears the count with the map.
		session.request(9, []);
		session.request(10, []);
		session.request(11, []);
		session.__failAllRuntimePending("gone");
		Assert.equals(0, session.__runtimePendingCount);
		Assert.isFalse(session.__hasRuntimePendingResponses());
	}
}

@:access(crossbyte.rpc.RPCCommands)
private class RobustCommands extends RPCCommands {
	public function new() {}

	@:rpc public function getName(id:Int):RPCResponse<String> {}
}

private class RobustHandler extends RPCHandler {
	public function new() {}

	@:rpc public function getName(id:Int):String {
		return "name-" + id;
	}
}

/**
 * Minimal in-memory `INetConnection` used only to satisfy `RPCSession` construction.
 * No real traffic is exchanged; these tests poke session internals directly.
 */
private class StubConnection implements INetConnection {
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
	public var protocol:Protocol = TCP;
	public var inTimestamp(default, null):Float = 0;
	public var outTimestamp(default, null):Float = 0;
	// Not counted: nothing reads them here.
	public var bytesSent(get, never):Float;
	public var bytesReceived(get, never):Float;
	public var messagesSent(get, never):Float;
	public var messagesReceived(get, never):Float;

	@:noCompletion private inline function get_bytesSent():Float {
		return 0.0;
	}

	@:noCompletion private inline function get_bytesReceived():Float {
		return 0.0;
	}

	@:noCompletion private inline function get_messagesSent():Float {
		return 0.0;
	}

	@:noCompletion private inline function get_messagesReceived():Float {
		return 0.0;
	}

	@:noCompletion private var __readEnabled:Bool = false;
	@:noCompletion private var __onData:ByteArrayInput->Void = input -> {};
	@:noCompletion private var __onClose:Reason->Void = reason -> {};
	@:noCompletion private var __onError:Reason->Void = reason -> {};
	@:noCompletion private var __onReady:Void->Void = () -> {};

	public function new() {}

	public function expose():Transport {
		return null;
	}

	public function send(data:ByteArray):Void {}

	public function close():Void {
		__readEnabled = false;
	}

	@:noCompletion private inline function get_remoteAddress():String {
		return "127.0.0.1";
	}

	@:noCompletion private inline function get_remotePort():Int {
		return 1;
	}

	@:noCompletion private inline function get_localAddress():String {
		return "127.0.0.1";
	}

	@:noCompletion private inline function get_localPort():Int {
		return 1;
	}

	@:noCompletion private inline function get_connected():Bool {
		return true;
	}

	@:noCompletion private inline function get_readEnabled():Bool {
		return __readEnabled;
	}

	@:noCompletion private inline function set_readEnabled(value:Bool):Bool {
		return __readEnabled = value;
	}

	@:noCompletion private inline function get_onData():ByteArrayInput->Void {
		return __onData;
	}

	@:noCompletion private inline function set_onData(value:ByteArrayInput->Void):ByteArrayInput->Void {
		return __onData = value != null ? value : input -> {};
	}

	@:noCompletion private inline function get_onClose():Reason->Void {
		return __onClose;
	}

	@:noCompletion private inline function set_onClose(value:Reason->Void):Reason->Void {
		return __onClose = value != null ? value : reason -> {};
	}

	@:noCompletion private inline function get_onError():Reason->Void {
		return __onError;
	}

	@:noCompletion private inline function set_onError(value:Reason->Void):Reason->Void {
		return __onError = value != null ? value : reason -> {};
	}

	@:noCompletion private inline function get_onReady():Void->Void {
		return __onReady;
	}

	@:noCompletion private inline function set_onReady(value:Void->Void):Void->Void {
		return __onReady = value != null ? value : () -> {};
	}
}
