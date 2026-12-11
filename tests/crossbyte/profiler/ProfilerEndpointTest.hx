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
import crossbyte.profiler._internal.ProfilerTools;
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

	// ==== MCP ====

	/** A client from before 2026-07-28, from its opening to a tool's answer. **/
	public function testAnAgentIsAnswered(async:Async):Void {
		var profiler:Profiler = Profiler.start(null, "asked");
		mcp('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}', [], (status, answer) -> {
			Assert.equals(200, status);
			Assert.equals("2025-06-18", answer.result.protocolVersion);
			Assert.equals(1, answer.id);
			Assert.notNull(answer.result.capabilities.tools);

			mcp('{"jsonrpc":"2.0","id":"two","method":"tools/list"}', ["MCP-Protocol-Version: 2025-06-18"], (_, listed) -> {
				Assert.equals("two", listed.id);
				var tools:Array<Dynamic> = listed.result.tools;
				Assert.same(["list_runtimes", "slow_ticks", "get_tick", "hotspots"], [for (tool in tools) tool.name]);
				Assert.isTrue(Lambda.foreach(tools, tool -> tool.annotations.readOnlyHint && tool.inputSchema.type == "object"));

				mcp('{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"slow_ticks","arguments":{"runtime":"asked","limit":1}}}', [], (_, called) -> {
					profiler.stop();
					Assert.isFalse(Reflect.hasField(called.result, "isError"), Json.stringify(called));
					var found:Dynamic = Json.parse(called.result.content[0].text);
					Assert.equals("asked", found.runtime);
					Assert.equals(1, found.slowest.length);
					async.done();
				});
			});
		});
	}

	/** One of 2026-07-28, which says what it is in every request. **/
	public function testAnAgentOfTheCurrentRevisionIsAnswered(async:Async):Void {
		var meta:String = '"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}';
		var version:String = "MCP-Protocol-Version: 2026-07-28";
		mcp('{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{$meta}}', [version, "Mcp-Method: server/discover"], (status, answer) -> {
			Assert.equals(200, status);
			Assert.equals("complete", answer.result.resultType);
			Assert.equals("2026-07-28", answer.result.supportedVersions[0]);

			var call:String = '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_runtimes","arguments":{},$meta}}';
			mcp(call, [version, "Mcp-Method: tools/call", "Mcp-Name: list_runtimes"], (_, called) -> {
				Assert.equals("complete", called.result.resultType);
				Assert.notNull(Json.parse(called.result.content[0].text).runtimes);

				// What its headers say has to be what its body does.
				mcp(call, [version, "Mcp-Method: tools/call", "Mcp-Name: hotspots"], (mismatched, refusal) -> {
					Assert.equals(400, mismatched);
					Assert.equals(-32020, refusal.error.code);

					mcp('{"jsonrpc":"2.0","id":4,"method":"no/such","params":{$meta}}', [version, "Mcp-Method: no/such"], (missing, unknown) -> {
						Assert.equals(404, missing);
						Assert.equals(-32601, unknown.error.code);
						async.done();
					});
				});
			});
		});
	}

	public function testAnAgentIsToldWhatIsWrong(async:Async):Void {
		mcp('{"jsonrpc":"2.0","id":1,"method":"tools/list"}', ["MCP-Protocol-Version: 1999-01-01"], (status, answer) -> {
			Assert.equals(400, status);
			Assert.equals(-32022, answer.error.code);
			Assert.equals("1999-01-01", answer.error.data.requested);

			mcp("not json", [], (status, answer) -> {
				Assert.equals(400, status);
				Assert.equals(-32700, answer.error.code);

				mcp('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"stop"}}', [], (_, answer) -> {
					Assert.equals(-32602, answer.error.code);

					mcp('{"jsonrpc":"2.0","method":"notifications/initialized"}', [], (status, _) -> {
						Assert.equals(202, status);
						async.done();
					});
				});
			});
		});
	}

	/** A page in a browser on this machine can reach a server on it, and is turned away. **/
	public function testAPageElsewhereIsRefused(async:Async):Void {
		var ask:String = '{"jsonrpc":"2.0","id":1,"method":"tools/list"}';
		mcp(ask, ["Origin: http://evil.example:8080"], (status, _) -> {
			Assert.equals(403, status);
			mcp(ask, ["Origin: null"], (status, _) -> {
				Assert.equals(403, status);
				mcp(ask, ["Origin: http://localhost.evil.example"], (status, _) -> {
					Assert.equals(403, status);
					mcp(ask, ["Origin: http://localhost:6274"], (status, _) -> {
						Assert.equals(200, status);
						fetch("/profiler/mcp", raw -> {
							Assert.isTrue(raw.indexOf("HTTP/1.1 405") == 0, raw.substr(0, 60));
							async.done();
						});
					});
				});
			});
		});
	}

	#if target.threaded
	/** A runtime that is stuck cannot be asked, which is what there is to say. **/
	public function testAStuckRuntimeIsSaidToBe(async:Async):Void {
		var other:CrossByte = SpreadSupport.runtime();
		var profiler:Profiler = Profiler.start(other, "stuck");
		Assert.isTrue(SpreadSupport.waitFor(() -> @:privateAccess profiler.__next > 2, 10.0), "the other runtime was not profiled");
		var free:Bool = false;
		other.post(() -> {
			while (!free) {
				crossbyte.sys.System.sleep(0.005);
			}
		});
		var patience:Float = ProfilerTools.patience;
		ProfilerTools.patience = 0.3;
		mcp('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow_ticks","arguments":{"runtime":"stuck"}}}', [], (_, answer) -> {
			Assert.isTrue(answer.result.isError);
			Assert.isTrue(Std.string(answer.result.content[0].text).indexOf("stuck in one callback") > 0, Json.stringify(answer));
			// Which are profiled can still be asked.
			mcp('{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_runtimes"}}', [], (_, listed) -> {
				free = true;
				ProfilerTools.patience = patience;
				SpreadSupport.stop([other]);
				Assert.isTrue(Std.string(listed.result.content[0].text).indexOf('"runtime":"stuck"') > 0, Json.stringify(listed));
				async.done();
			});
		});
	}
	#end

	private function mcp(message:String, headers:Array<String>, then:(status:Int, answer:Dynamic) -> Void):Void {
		fetch("/profiler/mcp", raw -> {
			var status:Null<Int> = Std.parseInt(raw.substr(9, 3));
			var text:String = body(raw);
			then(status == null ? 0 : status, StringTools.startsWith(text, "{") ? Json.parse(text) : null);
		}, "POST", headers, message);
	}

	private static function body(raw:String):String {
		return raw.substr(raw.indexOf("\r\n\r\n") + 4);
	}

	private function fetch(path:String, then:String->Void, method:String = "GET", ?headers:Array<String>, message:String = ""):Void {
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
			var extra:String = headers == null ? "" : [for (header in headers) header + "\r\n"].join("");
			client.writeUtfBytes('$method $path HTTP/1.1\r\nHost: localhost\r\nContent-Length: ${message.length}\r\n$extra\r\n$message');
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
