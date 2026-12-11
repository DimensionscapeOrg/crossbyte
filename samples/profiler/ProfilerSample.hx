import crossbyte.Timer;
import crossbyte.core.CrossByte;
import crossbyte.core.ServerApplication;
import crossbyte.events.Event;
import crossbyte.events.TickEvent;
import crossbyte.http.HTTPServer;
import crossbyte.http.HTTPServerConfig;
import crossbyte.metrics.Metrics;
import crossbyte.metrics.MetricsEndpoint;
import crossbyte.profiler.Profiler;
import crossbyte.profiler.ProfilerEndpoint;
import crossbyte.profiler.ProfilerReport;
import crossbyte.profiler.ProfilerZone;

/**
	A server with something to profile: a made-up game world stepped sixty
	times a second, whose paths now and then take far too long to find, and a
	second runtime with work of its own.

	With no argument it runs for five seconds and saves what it recorded as a
	page. Given "serve", it shows it live until it is stopped.
**/
class ProfilerSample extends ServerApplication {
	static final STEP = new ProfilerZone("world.step");
	static final PATHS = new ProfilerZone("world.paths");
	static final MOVE = new ProfilerZone("world.move");

	private final serving:Bool;
	private var steps:Int = 0;

	public static function main():Void {
		new ProfilerSample();
	}

	public function new() {
		serving = Sys.args().indexOf("serve") >= 0;
		super();
		addEventListener(Event.INIT, _ -> begin());
	}

	private function begin():Void {
		crossByte.tps = 60;
		crossByte.addEventListener(TickEvent.TICK, _ -> step());
		Timer.setInterval(0.25, 0.25, () -> spend(0.0004));

		var profiler:Profiler = Profiler.start();
		profiler.publish();

		var background:CrossByte = CrossByte.make(POLL);
		background.post(() -> {
			background.tps = 20;
			background.addEventListener(TickEvent.TICK, _ -> spend(0.003));
		});
		Profiler.start(background, "background");

		if (serving) {
			var config = new HTTPServerConfig("127.0.0.1", 8090);
			config.middleware.push(ProfilerEndpoint.middleware());
			config.middleware.push(MetricsEndpoint.middleware());
			new HTTPServer(config);
			Sys.println("http://127.0.0.1:8090/profiler");
			return;
		}

		Timer.setTimeout(5.0, () -> {
			ProfilerReport.save(profiler, "profile.html");
			Sys.println("Saved profile.html.");
			Sys.print(Metrics.shared.toPrometheus());
			shutdown();
		});
	}

	private function step():Void {
		STEP.begin();
		PATHS.begin();
		// Every two seconds, one that takes longer than a tick has.
		spend(++steps % 120 == 0 ? 0.024 : 0.0012);
		PATHS.end();
		MOVE.begin();
		spend(0.0006);
		MOVE.end();
		STEP.end();
	}

	// Stands in for work.
	private static function spend(seconds:Float):Void {
		var end:Float = haxe.Timer.stamp() + seconds;
		while (haxe.Timer.stamp() < end) {}
	}
}
