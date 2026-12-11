package crossbyte.profiler;

import crossbyte.core.CrossByte;
import crossbyte.errors.ArgumentError;
import crossbyte.events.Event;
import crossbyte.events.ProgressEvent;
import crossbyte.http.HTTPRequestHandler;
import crossbyte.http.HTTPServer;
import crossbyte.http.HTTPServerConfig;
import crossbyte.http.HTTPTestSupport;
import crossbyte.net.Socket;
#if target.threaded
import crossbyte.net.SpreadSupport;
#end
import haxe.Json;
import utest.Assert;
import utest.Async;

/** The profiler's page and what it asks for, from a live server. **/
@:timeout(20000)
class ProfilerEndpointTest extends utest.Test {
	public function testThePathHasToBeOne():Void {
		Assert.raises(() -> ProfilerEndpoint.middleware("profiler"), ArgumentError);
		Assert.raises(() -> ProfilerEndpoint.middleware("/"), ArgumentError);
		Assert.notNull(ProfilerEndpoint.middleware("/admin/profiler/"));
	}

	public function testThePageIsServed(async:Async):Void {
		fetch("/profiler", raw -> {
			Assert.isTrue(raw.indexOf("HTTP/1.1 200") == 0, raw.substr(0, 60));
			Assert.isTrue(raw.indexOf("<title>CrossByte Profiler") > 0);
			Assert.isTrue(raw.indexOf("text/html") > 0);
			async.done();
		});
	}

	public function testTheServersOwnRuntimeIsReadLive(async:Async):Void {
		var profiler:Profiler = Profiler.start(null, "endpoint");
		fetch("/profiler/runtimes", raw -> {
			var listed:Array<Dynamic> = Json.parse(body(raw));
			Assert.isTrue(Lambda.exists(listed, entry -> entry.id == "endpoint" && entry.startedAtMs == profiler.__startedAt));

			fetch("/profiler/trace?runtime=endpoint&after=-1", answer -> {
				profiler.stop();
				var lines:Array<String> = StringTools.trim(body(answer)).split("\n");
				Assert.equals("session_start", Json.parse(lines[0]).kind);
				Assert.isTrue(lines.length > 1, "no tick had ended by the time the page asked");
				Assert.equals("tick", Json.parse(lines[1]).stream);
				Assert.equals("endpoint", Json.parse(lines[1]).runtimeId);
				async.done();
			});
		});
	}

	#if target.threaded
	/** One on a thread of its own answers from there. **/
	public function testAnotherRuntimeIsReadOnItsOwnThread(async:Async):Void {
		var other:CrossByte = SpreadSupport.runtime();
		var profiler:Profiler = Profiler.start(other, "elsewhere");
		Assert.isTrue(SpreadSupport.waitFor(() -> @:privateAccess profiler.__next > 2, 10.0), "the other runtime was not profiled");
		fetch("/profiler/trace?runtime=elsewhere", raw -> {
			Assert.isTrue(raw.indexOf("HTTP/1.1 200") == 0, raw.substr(0, 60));
			Assert.isTrue(raw.indexOf('"stream":"tick"') > 0);
			SpreadSupport.stop([other]);
			Assert.isTrue(SpreadSupport.waitFor(() -> !profiler.recording, 10.0), "it went on recording a runtime that had exited");
			async.done();
		});
	}
	#end

	public function testARuntimeThatIsNotProfiledIsNotFound(async:Async):Void {
		fetch("/profiler/trace?runtime=nobody&after=x", raw -> {
			Assert.isTrue(raw.indexOf("HTTP/1.1 404") == 0, raw.substr(0, 60));
			async.done();
		});
	}

	/** Including those that only begin as its path does. **/
	public function testOtherPathsPassThrough(async:Async):Void {
		fetch("/profilers", raw -> {
			Assert.equals("passed on", body(raw));
			async.done();
		});
	}

	public function testOnlyReadsAreAnswered(async:Async):Void {
		fetch("/profiler", raw -> {
			Assert.isTrue(raw.indexOf("HTTP/1.1 405") == 0, raw.substr(0, 60));
			async.done();
		}, "POST");
	}

	/** A slow request is named by its method and the first part of its path. **/
	public function testASlowRequestIsNamed(async:Async):Void {
		var profiler:Profiler = Profiler.start(null, "requests");
		fetch("/slow/player-17", raw -> {
			Assert.equals("passed on", body(raw));
			HTTPTestSupport.pumpMoreAsync(2, () -> {
				var trace:String = profiler.__trace(-1.0, 0);
				profiler.stop();
				Assert.isTrue(trace.indexOf('"HTTP GET /slow"') > 0, trace.split("
")[0]);
				Assert.isTrue(trace.indexOf("player-17") < 0);
				async.done();
			});
		});
	}

	private static function body(raw:String):String {
		return raw.substr(raw.indexOf("\r\n\r\n") + 4);
	}

	private function fetch(path:String, then:String->Void, method:String = "GET"):Void {
		var config = new HTTPServerConfig("127.0.0.1", 0);
		// The answer ends where the connection does.
		config.keepAlive = false;
		config.compression.enabled = false;
		config.middleware.push(ProfilerEndpoint.middleware());
		config.middleware.push((handler:HTTPRequestHandler, ?next:Dynamic->Void) -> {
			if (StringTools.startsWith(handler.requestPath, "/slow")) {
				var end:Float = haxe.Timer.stamp() + 0.005;
				while (haxe.Timer.stamp() < end) {}
			}
			handler.respond(200, "text/plain", "passed on");
		});

		var server = new HTTPServer(config);
		var client = new Socket();
		var raw:StringBuf = new StringBuf();
		var closed:Bool = false;
		client.addEventListener(Event.CONNECT, _ -> {
			client.writeUtfBytes('$method $path HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n');
			client.flush();
		});
		client.addEventListener(ProgressEvent.SOCKET_DATA, _ -> {
			if (client.bytesAvailable > 0) {
				raw.add(client.readUtfBytes(client.bytesAvailable));
			}
		});
		client.addEventListener(Event.CLOSE, _ -> closed = true);

		HTTPTestSupport.connectThen(client, server, () -> {
			HTTPTestSupport.pumpUntilAsync(() -> closed, 10.0, finished -> {
				Assert.isTrue(finished, '$path was not answered');
				try {
					client.close();
				} catch (_:Dynamic) {}
				server.close();
				then(raw.toString());
			});
		});
	}
}
