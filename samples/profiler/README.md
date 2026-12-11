# Profiler Sample

`profiler` is a server with something to find: a made-up game world whose paths, every two seconds, take longer to
work out than a tick has, and a second runtime with work of its own.

- With no argument it runs for five seconds, saves what it recorded as `profile.html`, prints its metrics and exits.
- `serve` shows it live at `http://127.0.0.1:8090/profiler` until it is stopped.

From `samples/profiler`:

```sh
haxe check.hxml
haxe cpp.hxml
..\..\export\profiler\ProfilerSample.exe serve
```
