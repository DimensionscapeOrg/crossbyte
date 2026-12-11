# Profiling a runtime

A profiler records where a runtime's time goes, tick by tick, so that when a server stutters you can see what held
it up. It attaches to a program as it runs: there is nothing to build differently, and a runtime nobody is profiling
pays next to nothing for it.

```haxe
import crossbyte.http.HTTPServer;
import crossbyte.http.HTTPServerConfig;
import crossbyte.profiler.Profiler;
import crossbyte.profiler.ProfilerEndpoint;

Profiler.start();

var config = new HTTPServerConfig("127.0.0.1", 8080);
config.middleware.push(ProfilerEndpoint.middleware());
new HTTPServer(config);
```

Open `http://127.0.0.1:8080/profiler` to watch it.

The page says how your program spends its time, and has no password of its own. Keep it on a private address, as
above, or put middleware that checks who is asking ahead of it.

## Reading it

The strip along the top has a bar for each tick, as tall as the work done in it. The dashed line is how long a tick
has; one that went past it is marked in red. Click a bar to see that tick, or drag across several.

Each tick's work is split into:

| Part | What ran |
| --- | --- |
| Timers | timers that were due |
| Posted callbacks | what other threads handed over with `CrossByte.post` |
| Tick listeners | `TickEvent.TICK` listeners |
| Sockets | what arrived: socket handlers, and the RPC calls and HTTP requests they led to |
| Sending | output held until the end of a pass |
| Idle collection | garbage collected between ticks, by `collectWhenIdle` |
| Waiting | the rest, and not work |

Below that, any one callback that took a tenth of a millisecond or more is shown by itself, by name where it has
one: an RPC method, an HTTP request's method and the first part of its path, or the class that owns a socket.
`Profiler.minimumZone` sets how long is long enough.

A collection the garbage collector starts for itself is not marked: it lengthens whatever it interrupted.

On Node and in a browser, the platform delivers sockets between ticks rather than in them, so what their handlers
take is not in a tick's parts. The ones that take long are still shown.

## Naming your own work

A `ProfilerZone` times a piece of your own code:

```haxe
import crossbyte.profiler.ProfilerZone;

class GameWorld {
	static final STEP = new ProfilerZone("world.step");
	static final PATHS = new ProfilerZone("world.paths");

	public function new() {}

	public function step():Void {
		STEP.begin();
		PATHS.begin();
		// find everyone's way
		PATHS.end();
		STEP.end();
	}
}
```

Make each one once and keep it. They nest, and they can stay in a release build. Name the kind of work, not whose it
is: no player's name or session's id.

## Catching a slow tick

You are rarely watching when it happens. `onSlowTick` is called after one, and `ProfilerReport` saves the ticks kept,
the last six hundred by default, as one file that opens in any browser:

```haxe
import crossbyte.profiler.Profiler;
import crossbyte.profiler.ProfilerReport;

var profiler = Profiler.start();
profiler.slowTick = 0.05; // seconds of work
profiler.onSlowTick = seconds -> ProfilerReport.save(profiler, "slow-tick.html");
```

It is called at most once for every `capacity` ticks, so a server that has fallen behind is not slowed further by
reporting it.

## Several runtimes

A profiler is of one runtime. Start one for each, from any thread, and the page lists them all:

```haxe
import crossbyte.core.CrossByte;
import crossbyte.profiler.Profiler;

var simulation = CrossByte.make(DEFAULT);
Profiler.start(simulation, "simulation");
```

Everything else on a `Profiler` belongs to the thread of the runtime it profiles; `post` gets you there.

## Asking an agent

The endpoint is an [MCP](https://modelcontextprotocol.io) server as well, at `/mcp` under its path, so an agent can
read the profiler for itself. For Claude Code:

```sh
claude mcp add --transport http profiler http://127.0.0.1:8080/profiler/mcp
```

Then ask it why the server stuttered. It has four tools, which only read:

| Tool | What it answers |
| --- | --- |
| `list_runtimes` | which runtimes are profiled, and whether each is keeping up or stuck |
| `slow_ticks` | the slowest ticks, and what took the time in each |
| `get_tick` | everything recorded of one tick |
| `hotspots` | what the time goes on overall |

A web page open on the same machine cannot use it: a request from a page anywhere but `localhost` is refused. A slow
HTTP request's name has part of its path in it, which its client chose, so an agent is told to take those names as
data and nothing more.

## In production

`publish` feeds the totals to [`Metrics`](../README.md), for a dashboard or an alert: `runtime_tick_seconds`, a
histogram of the work in each tick, `runtime_phase_seconds_total`, the time in each part, and gauges of the
runtime's lag, overruns and timer backlog. With `callbacks` off, a tick costs a few readings of the clock however
busy it is:

```haxe
import crossbyte.profiler.Profiler;

var profiler = Profiler.start();
profiler.callbacks = false;
profiler.publish();
```

What it costs, natively, on the machine [performance.md](performance.md) describes:

| | A tick | A one-way RPC call | A zone |
| --- | --- | --- | --- |
| no profiler | 61 ns | 62 ns | 1 ns |
| `callbacks` off | 216 ns | 62 ns | 46 ns |
| `callbacks` on | 201 ns | 100 ns | 46 ns |

None of it allocates, natively or on the JVM. `haxe tests/perf/profiler/bench.hxml` measures it again.

## What it does not do

It says which callback or zone took the time, not which function inside it. For that, use the profiler your target
has: Tracy, perf or Visual Studio natively, Java Flight Recorder on the JVM, `node --cpu-prof` on Node.
