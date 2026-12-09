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
		var all = Sys.args().indexOf("--all") >= 0;
		crossbyte.test.TestHarness.run(function(runner:utest.Runner):Void {
			if (all) {
				crossbyte.test.TestSuites.addNativeSmoke(runner);
				return;
			}
			crossbyte.test.PortableSuite.add(runner);
			crossbyte.test.TestSuites.addCore(runner);
			crossbyte.test.TestSuites.addTimers(runner);
			crossbyte.test.TestSuites.addEvents(runner);
			crossbyte.test.TestSuites.addDataStructures(runner);
			crossbyte.test.TestSuites.addIO(runner);
			crossbyte.test.TestSuites.addNet(runner);
			crossbyte.test.TestSuites.addRPC(runner);
		});
	}
}
