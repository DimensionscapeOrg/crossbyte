package crossbyte.profiler;

// Not built for the browser, which cannot listen; see MetricsEndpoint.
#if !(js && !nodejs)
import crossbyte.errors.ArgumentError;
import crossbyte.http.HTTPRequestHandler;
import crossbyte.profiler._internal.ProfilerMCP;
import crossbyte.profiler._internal.ProfilerViewer;

/**
 * Shows every running `Profiler` in a browser, as its ticks are recorded.
 *
 * ```haxe
 * import crossbyte.http.HTTPServer;
 * import crossbyte.http.HTTPServerConfig;
 * import crossbyte.profiler.Profiler;
 * import crossbyte.profiler.ProfilerEndpoint;
 *
 * Profiler.start();
 *
 * var config = new HTTPServerConfig("127.0.0.1", 8080);
 * config.middleware.push(ProfilerEndpoint.middleware());
 * new HTTPServer(config); // http://127.0.0.1:8080/profiler
 * ```
 *
 * Requests to the path, and to what is under it, are answered here;
 * everything else passes through. A page being looked at asks for new ticks
 * four times a second, which the profiled runtime answers between its other
 * work.
 *
 * An agent can ask it too: `/mcp` under the path is an MCP server, whose
 * tools say which ticks were slow and where the time goes. They only read.
 *
 * **Exposure.** The endpoint is unauthenticated, and says how the program
 * spends its time, so anyone who can reach the port can read it. Bind the
 * server to a private interface, as above, or put an authentication
 * middleware ahead of this one.
 */
class ProfilerEndpoint {
	/** Default path served. **/
	public static inline final DEFAULT_PATH:String = "/profiler";

	@:noCompletion private static inline final TRACE_TYPE:String = "application/x-ndjson; charset=utf-8";

	/**
	 * Builds middleware that serves the viewer at `path`.
	 *
	 * @param path Path to answer. Defaults to `/profiler`.
	 * @throws ArgumentError If the path is not one, or is the server's root.
	 */
	public static function middleware(?path:String):(HTTPRequestHandler, ?Dynamic->Void) -> Void {
		var base:String = (path == null || path == "") ? DEFAULT_PATH : path;
		if (!StringTools.startsWith(base, "/")) {
			throw new ArgumentError('Profiler path must begin with "/" (got "$base").');
		}
		while (StringTools.endsWith(base, "/")) {
			base = base.substr(0, base.length - 1);
		}
		if (base == "") {
			throw new ArgumentError("The profiler's path cannot be the server's root.");
		}

		return function(handler:HTTPRequestHandler, next:?Dynamic->Void):Void {
			var asked:String = handler.requestPath;
			if (asked != base && !StringTools.startsWith(asked, base + "/")) {
				next();
				return;
			}
			if (asked == base + "/mcp") {
				ProfilerMCP.handle(handler);
				return;
			}
			if (handler.method != "GET" && handler.method != "HEAD") {
				handler.respond(405, "text/plain; charset=utf-8", "Method Not Allowed");
				return;
			}

			switch (asked.substr(base.length)) {
				case "" | "/":
					handler.respond(200, "text/html; charset=utf-8", ProfilerViewer.page());
				case "/runtimes":
					handler.respond(200, "application/json", __runtimes());
				case "/trace":
					__answerTrace(handler);
				default:
					handler.respond(404, "text/plain; charset=utf-8", "Not Found");
			}
		};
	}

	@:noCompletion private static function __runtimes():String {
		return haxe.Json.stringify([
			for (profiler in Profiler.all()) {id: profiler.name, startedAtMs: profiler.__startedAt}
		]);
	}

	@:noCompletion private static function __answerTrace(handler:HTTPRequestHandler):Void {
		var name:String = "";
		var after:Float = -1.0;
		for (pair in (handler.queryString : String).split("&")) {
			var cut:Int = pair.indexOf("=");
			var value:String = cut < 0 ? "" : StringTools.urlDecode(pair.substr(cut + 1));
			switch (cut < 0 ? pair : pair.substr(0, cut)) {
				case "runtime":
					name = value;
				case "after":
					after = Std.parseFloat(value);
				default:
			}
		}
		if (Math.isNaN(after)) {
			after = -1.0;
		}

		for (profiler in Profiler.all()) {
			if (profiler.name != name) {
				continue;
			}
			// Read on the profiled runtime's thread; the handler takes its
			// answer from any.
			var read = function():Void {
				var body:String;
				try {
					body = profiler.trace(after);
				} catch (error:Dynamic) {
					handler.respond(500, "text/plain; charset=utf-8", "The trace could not be read");
					return;
				}
				handler.respond(200, TRACE_TYPE, body);
			};
			if (profiler.runtime.__isOwnThread()) {
				read();
				return;
			}
			if (profiler.runtime.post(read)) {
				return;
			}
		}
		handler.respond(404, "text/plain; charset=utf-8", "Not Found");
	}
}
#end
