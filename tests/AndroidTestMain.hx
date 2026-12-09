/**
	The suite an Android device runs: built as an hxcpp executable for the
	device's ABI, pushed to `/data/local/tmp` and started with `adb shell`.
	`ci/android-tests.hxml` builds it; `docs/targets.md` says how to run it.

	By default, the portable suite (what the browser and Node run) and the
	native groups a game client leans on: the runtime and its timers, the data
	structures, events, IO, networking over loopback and RPC. `--all` runs
	`addNativeSmoke`, what Windows CI runs, which also takes in what Android
	does not have (IPC) or a device rarely needs (the databases, the system
	tools); its failures there are expected and named in `docs/targets.md`.

	`CB_REMOTE_PEER=host:port` points `RemotePeerTest` at an
	`AndroidPeerServer`, so the `tcp://` and `ws://` cases leave the device.
**/
class AndroidTestMain {
	public static function main():Void {
		// A child process some cases start from this same program (the
		// logger's, the metrics registry's), handled as NativeSmokeMain does.
		for (argument in Sys.args()) {
			if (StringTools.startsWith(argument, "--crossbyte-child=")) {
				NativeSmokeMain.main();
				return;
			}
		}
		var all = Sys.args().indexOf("--all") >= 0;
		crossbyte.test.TestHarness.run(function(runner:utest.Runner):Void {
			if (all) {
				crossbyte.test.TestSuites.addNativeSmoke(runner);
				return;
			}
			// The portable suite and the groups share cases (FixedStep and
			// PeerClock are in both), and utest takes a case once.
			var once = new OnceRunner(runner);
			crossbyte.test.PortableSuite.add(once);
			crossbyte.test.TestSuites.addCore(once);
			crossbyte.test.TestSuites.addTimers(once);
			crossbyte.test.TestSuites.addEvents(once);
			crossbyte.test.TestSuites.addDataStructures(once);
			crossbyte.test.TestSuites.addIO(once);
			crossbyte.test.TestSuites.addNet(once);
			crossbyte.test.TestSuites.addRPC(once);
		});
	}
}

/** Passes each case class to `target` the first time it is added, and drops it after. **/
private class OnceRunner extends utest.Runner {
	private final __target:utest.Runner;
	private final __seen:Map<String, Bool> = new Map();

	public function new(target:utest.Runner) {
		super();
		__target = target;
	}

	override public function addCase(test:Dynamic, setup = "setup", teardown = "teardown", prefix = "test", ?pattern:EReg, setupAsync = "setupAsync",
			teardownAsync = "teardownAsync"):Void {
		var name = Type.getClassName(Type.getClass(test));
		if (__seen.exists(name)) {
			return;
		}
		__seen.set(name, true);
		__target.addCase(test, setup, teardown, prefix, pattern, setupAsync, teardownAsync);
	}
}
