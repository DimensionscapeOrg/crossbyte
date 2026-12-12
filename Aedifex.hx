package;

import aedifex.build.Project;
import aedifex.build.ProjectSpec;
import aedifex.build.ProjectSpec.LibrarySpec;

class Aedifex {
	public static final project:ProjectSpec = Project
		.library("crossbyte")
		.tags(["crossbyte", "networking", "http", "rpc", "server", "ipc", "tools"])
		.description("Cross-platform Haxe runtime and networking framework for event-driven applications, services, IPC, RPC, and systems-oriented tools.")
		.version("1.2.0")
		.github("dimensionscapeorg/crossbyte")
		.license("Apache")
		.releaseNote("1.2.0: a profiler that shows where a runtime's ticks go, live in a browser and to agents over MCP; HTTP/3 for servers and URLRequest; a pass's TCP writes sent from helper threads; and RPC map patches that compare each entry once a round instead of once for every observer.")
		.contributor("Dimensionscape")
		.classPath("src")
		.source("src")
		.dependency(LibrarySpec.haxelib("emitter", null, "2.0.0"))
		.task("interp-tests", "haxe", ["ci/interp-tests.hxml"], null, "Run the fast interpreted CrossByte test suite.")
		.task("native-tests", "haxe", ["ci/native-tests.hxml"], null, "Build the native CrossByte smoke test executable.")
		.task("jvm-smoke-tests", "haxe", ["ci/jvm-smoke.hxml"], null, "Build the jvm smoke test jar (core non-networking suites). Run with: java -jar export/jvm/CrossByteJvmSmoke.jar")
		.task("browser-interop", "haxe", ["ci/browser-interop.hxml"], null, "Build the peer that talks to a real browser. Run with: node ci/interop/run.js")
		.task("docs-api", "haxe", ["ci/docs-api.hxml"], null, "Generate CrossByte API XML/doc build artifacts.")
		.task("package", "haxe", ["ci/package.hxml"], null, "Build dist/crossbyte-<version>.zip, the haxelib release, from the committed tree.")
		.task("docs-site", "haxelib", [
			"run",
			"dox",
			"-i",
			"export/docs-api/crossbyte.xml",
			"-o",
			"export/docs-site",
			"--title",
			"CrossByte",
			"--toplevel-package",
			"crossbyte",
			"--include",
			"^crossbyte(\\.|$)",
			"--exclude",
			"\\._internal(\\.|$)",
			"-D",
			"version",
			"1.2.0",
			"-D",
			"source-path",
			"https://github.com/dimensionscapeorg/crossbyte/blob/main/src/",
			"-D",
			"website",
			"https://github.com/dimensionscapeorg/crossbyte",
			"-D",
			"logo",
			"crossbyte.png",
			"-D",
			"description",
			"CrossByte API reference"
		], null, "Generate the browsable CrossByte dox site from the exported API XML.")
		.task("cpp-api-audit", "haxe", ["ci/cpp-api-audit.hxml"], null, "Perform the hxcpp API surface audit build.")
		.task("cpp-timer-burst-audit", "haxe", ["ci/cpp-timer-burst-audit.hxml"], null, "Type-check the timer burst API surface for hxcpp targets.")
		.task("cpp-precision-tick-audit", "haxe", ["ci/cpp-precision-tick-audit.hxml"], null, "Type-check the precision tick frame wait, which no test suite compiles.")
		.task("localconnection-integration", "haxe", ["tests/integration/localconnection.hxml"], null, "Build the native local transport integration harness.")
		.task("postgres-tests", "haxe", ["ci/postgres-tests.hxml"], null, "Build the PostgreSQL integration suite (needs a live server to run).")
		.task("sample-websocket-echo-check", "haxe", ["check.hxml"], "samples/websocket-echo", "Type-check the websocket echo sample.")
		// Unlike the other samples this one terminates on its own and reports
		// a pass/fail exit status, so CI runs the built binary rather than
		// stopping at the build. See the "Run websocket echo sample" step.
		.task("sample-websocket-echo-cpp", "haxe", ["cpp.hxml"], "samples/websocket-echo", "Build the websocket echo sample.")
		.task("sample-socket-chat-check", "haxe", ["check.hxml"], "samples/socket-chat", "Type-check the socket chat sample.")
		.task("sample-socket-chat-server-cpp", "haxe", ["server-cpp.hxml"], "samples/socket-chat", "Build the socket chat server sample.")
		.task("sample-socket-chat-client-cpp", "haxe", ["client-cpp.hxml"], "samples/socket-chat", "Build the socket chat client sample.")
		.task("sample-rpc-greeter-check", "haxe", ["check.hxml"], "samples/rpc-greeter", "Type-check the RPC greeter sample.")
		.task("sample-rpc-greeter-cpp", "haxe", ["cpp.hxml"], "samples/rpc-greeter", "Build the RPC greeter sample.")
		.task("sample-localconnection-check", "haxe", ["check.hxml"], "samples/localconnection", "Type-check the local transport sample.")
		.task("sample-localconnection-cpp", "haxe", ["cpp.hxml"], "samples/localconnection", "Build the local transport sample.")
		.task("sample-sharedchannel-check", "haxe", ["check.hxml"], "samples/sharedchannel", "Type-check the shared channel sample.")
		.task("sample-sharedchannel-cpp", "haxe", ["cpp.hxml"], "samples/sharedchannel", "Build the shared channel sample.")
		.task("sample-sharedobject-check", "haxe", ["check.hxml"], "samples/sharedobject", "Type-check the shared object sample.")
		.task("sample-sharedobject-cpp", "haxe", ["cpp.hxml"], "samples/sharedobject", "Build the shared object sample.")
		.task("sample-simple-application-check", "haxe", ["check.hxml"], "samples/simple-application", "Type-check the simple application sample.")
		.task("sample-simple-application-cpp", "haxe", ["cpp.hxml"], "samples/simple-application", "Build the simple application sample.")
		.task("sample-arena-check", "haxe", ["check.hxml"], "samples/arena", "Type-check the arena sample.")
		.task("sample-arena-cpp", "haxe", ["cpp.hxml"], "samples/arena", "Build the arena sample.")
		.task("sample-udp-check", "haxe", ["check.hxml"], "samples/udp", "Type-check the UDP sample.")
		.task("sample-udp-cpp", "haxe", ["cpp.hxml"], "samples/udp", "Build the UDP sample.")
		.task("sample-rudp-check", "haxe", ["check.hxml"], "samples/rudp", "Type-check the reliable datagram sample.")
		.task("sample-rudp-cpp", "haxe", ["cpp.hxml"], "samples/rudp", "Build the reliable datagram sample.")
		.task("sample-profiler-check", "haxe", ["check.hxml"], "samples/profiler", "Type-check the profiler sample.")
		.task("sample-profiler-cpp", "haxe", ["cpp.hxml"], "samples/profiler", "Build the profiler sample.")
		.task("sample-web-server-check", "haxe", ["check.hxml"], "samples/web-server", "Type-check the web server sample.")
		.task("sample-web-server-cpp", "haxe", ["cpp.hxml"], "samples/web-server", "Build the web server sample.")
		.task("sample-http2-check", "haxe", ["check.hxml"], "samples/http2", "Type-check the HTTP/2 sample.")
		.task("sample-http2-cpp", "haxe", ["cpp.hxml"], "samples/http2", "Build the HTTP/2 sample.")
		.task("sample-multicore-check", "haxe", ["check.hxml"], "samples/multicore", "Type-check the multicore sample.")
		.task("sample-multicore-cpp", "haxe", ["cpp.hxml"], "samples/multicore", "Build the multicore sample.")
		.task("sample-windows-service-check", "haxe", ["check.hxml"], "samples/windows-service", "Type-check the Windows service sample.")
		.task("sample-windows-service-cpp", "haxe", ["cpp.hxml"], "samples/windows-service", "Build the Windows service sample.")
		.task("sample-worker-check", "haxe", ["check.hxml"], "samples/worker", "Type-check the worker sample.")
		.task("sample-worker-cpp", "haxe", ["cpp.hxml"], "samples/worker", "Build the worker sample.")
		.done();
}
