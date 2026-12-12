# Targets

CrossByte builds natively through hxcpp, and for the JVM, Node.js, HashLink, Neko and the Haxe interpreter; some of
its classes build for PHP. Native builds have every feature. What a target cannot do, its class says at the member,
usually through `isSupported`.

## Native (hxcpp)

Windows, Linux, macOS and Android ([below](#android)). Native builds need the `production` branch of the
[`dimensionscape/hxcpp`](https://github.com/dimensionscape/hxcpp) fork:

```sh
haxelib git hxcpp https://github.com/dimensionscape/hxcpp.git production
```

Only native builds have IPC (`LocalConnection`, `SharedChannel`, `SharedObject`), WebRTC (DTLS needs mbedTLS),
SQLite, PostgreSQL through libpq, and the libsodium, BLAKE3 and mbedTLS crypto. A native process can hold about 2 GB
of objects unless built with `-D HXCPP_GC_BIG_BLOCKS`; see [runtime.md](runtime.md#memory-and-the-native-collector).

### Faster native builds

Two hxcpp options make a native release build faster to run and slower to build. Neither changes what the program
does.

`-D HXCPP_OPTIMIZE_LINK` turns on link-time optimisation. hxcpp writes each class to a file of its own, and without
it the compiler cannot inline one class's code into another's. On Windows it cut the dense spatial grid's step by a
third and the replication codecs by 12 to 16%, and the build took about three times as long. With Clang on Linux
it needs a libhxcpp newer than 6.0.0-rc.1; older hxcpp leaves `-flto` off the link line, and the build does not link.

[libhxcpp](https://github.com/openfl/libhxcpp)'s `-D HXCPP_PGO` adds profile-guided optimisation on top, with MSVC,
GCC or Clang. Build the program instrumented, run it on the work it is for, and build it again from what that run
counted:

```sh
haxe build.hxml -D HXCPP_PGO=generate
./Main
haxe build.hxml -D HXCPP_PGO=use
```

Trained and timed on the replication benchmark, a best case, it took a further 4 to 29% off the codecs' times
with MSVC, 19 to 43% with GCC and 12 to 46% with Clang.

The instrumented program writes its counts when it exits normally: returning from `main`, `CrossByte.exit`, or a
Ctrl+C or `SIGTERM` handled by `ProcessLifecycle.installDefaultHandlers()`. A process that is killed writes none.
libhxcpp's
[ProfileGuidedOptimisation.md](https://github.com/openfl/libhxcpp/blob/main/docs/ProfileGuidedOptimisation.md)
covers the rest.

## Android

Proven on an Android emulator: API 30, x86_64, built with NDK 28.2. Not proven: API 34 (no emulator image for it booted
where this was tested), a phone, and TLS, whose tests make their certificates with an `openssl` command a device does
not have. The suite also builds for arm64.

The proof is `tests/AndroidTestMain.hx`, run on the emulator as a program of its own: the portable suite, and the runtime,
timer, event, data structure, IO, networking and RPC tests, with `NetConnection` and `RPCSession` over `tcp://` and
`ws://` to a server on another machine.

Where Android differs from Linux:

- **No IPC.** `LocalConnection`, `SharedChannel` and `SharedObject` report `isSupported` as false and throw an
  `IllegalOperationError` that says why: Android's C library has no `shm_open`, and an app has no `/tmp`.
- **File creation times need API 30.** Below it, a file's creation time is not available.
- **Connecting takes a spare descriptor.** Android marks each outgoing connection through its network daemon, over a
  socket of its own, so a process with no descriptor left cannot connect.
- **UDP receive buffers are small.** The system caps `receiveBufferSize` (about 512 KB on the emulator), so a larger burst
  of datagrams is dropped unless it is read as it arrives.

In a Lime app, nothing more is needed: `lime build android` compiles CrossByte into the app like any other library.

### Running the suite on a device

`ci/android-tests.hxml` builds it for an emulator (`AndroidTestMain-x86_64`), and `ci/android-tests-arm64.hxml` for a
phone (`AndroidTestMain-64`). Both need `ANDROID_NDK_ROOT`. CI builds both, and runs neither, having no device.

```sh
haxe ci/android-tests.hxml
adb shell mkdir -p /data/local/tmp/cb
adb push export/android-tests/AndroidTestMain-x86_64 /data/local/tmp/cb/AndroidTestMain
adb push export/android-tests/libcrossbyte_fakepq.so /data/local/tmp/cb/
adb push export/android-tests/resources /data/local/tmp/cb/
adb shell chmod 755 /data/local/tmp/cb/AndroidTestMain
adb shell "cd /data/local/tmp/cb && LD_LIBRARY_PATH=. ./AndroidTestMain"
```

For the cases that leave the device, build and run the server on the machine it can reach, and name it with
`CB_REMOTE_PEER`. An emulator reaches the machine it runs on at 10.0.2.2:

```sh
haxe ci/android-peer-server.hxml
export/android-peer-server/AndroidPeerServer 47100
adb shell "cd /data/local/tmp/cb && CB_REMOTE_PEER=10.0.2.2:47100 LD_LIBRARY_PATH=. ./AndroidTestMain"
```

utest counts a warning as a failure, and the TLS cases warn on a device, so a run that passes exits 1 reporting
`errors: 0` and `failures: 0`. `--all` runs everything Windows CI does, including what Android does not have.

### iOS

Not proven: it needs a Mac to build and run on. Expect to need:

- hxcpp's `iphoneos` and `iphonesim` builds with Xcode, and a program of its own like `AndroidTestMain`.
- IPC refused as on Android: an app's sandbox has no shared `/tmp`, and names a POSIX shared memory object only inside
  an app group.
- Connections that end while the app is suspended, which iOS does soon after it leaves the screen: the client redials when
  it returns, as `RPCSession.dial` does.

## JVM

Each runtime is a thread, and they run at once. MySQL goes through Connector/J on the class path, without the TLS or
limit settings of the native client. SQLite goes through the sqlite-jdbc driver on the class path, with what the native
driver has: statements kept and bound, `executeEach`, `openAsync()` and `cancel()`; [data.md](data.md#sqlite) says what
differs. Reliable UDP encryption uses CrossByte's own ChaCha20-Poly1305, since Java 8 has none, and `Argon2id`
CrossByte's own Argon2id, since no JDK has one: its hashes verify natively and the native ones here, and a verify at the
interactive limits takes about 70 ms where libsodium takes about 35. ALPN, and so HTTP/2 over TLS, works natively and on
the jvm only. HTTP/3 works on both, client and server, and on Node for a server; Java 8 has neither X25519 nor
ChaCha20-Poly1305, so there it offers P-256 and AES. Natively an HTTP/3 connection finds the largest datagram its path
carries, up to 1,452 bytes; the JDK and Node cannot set the don't-fragment bit that path MTU discovery needs, so there it
keeps to 1,200, which every path carries.

A TCP, UDP or reliable UDP message allocates nothing on a runtime's side, under Java 8 and from Java 11, but for one
thing in the JDK: its selector boxes the descriptor of each socket it finds ready once the number is past 127, as a
busy server's all are, 16 bytes each time. HotSpot's `-XX:AutoBoxCacheMax=65536` keeps those boxes made once.

On Windows, from Java 16, a connect to a loopback address that Windows refuses fails at once: nothing listening, or
a listener whose queue is full. Natively and on Java 8, Windows tries such a connect again for two seconds, so one to
a local server too busy to accept usually gets in once it catches up; from Java 16 it gets an `ioError` instead.

## Node.js

Needs `hxnodejs`. Every runtime shares Node's one thread, so a server spread over runtimes is refused: run several
processes instead (Node's `cluster`). `Argon2id` needs Node 24.7 or later. There are no database clients, since a
blocking driver cannot run there. A socket keeps its buffers' storage when idle.

## Browsers

A plain `--js` build, without `hxnodejs`, runs in a page. Make the application with `Application`, as on any other
target; the runtime runs on the page's own event loop. A page connects and cannot listen: a `Socket` is the page's
WebSocket, so `NetConnection` takes `ws://` and `wss://` (and `tcp://`, the same thing), and its server is a
`ServerWebSocket` or a `NetHost` made from a `ws://` or `wss://` URI. It takes `webrtc+ws://` and `webrtc+wss://`
too, over the page's `RTCPeerConnection`, to a native `NetHost` made from the same URI: the one way a page has to
send a message that need not arrive (see [webrtc.md](webrtc.md)). RPC, timers and events work as
elsewhere. Files, UDP, reliable UDP, IPC, threads and databases are not there.

## PHP

Some classes are built for PHP code to use, and these are tested on PHP 8 (`ci/php-tests.hxml`): SQLite through
PHP's `sqlite3` extension (`open()` only; see [data.md](data.md#sqlite)), `BCrypt` through PHP's own
`password_hash` and `password_verify`, `SecureRandom`, HMAC-SHA256, JWTs (`JWT`, `JWKSet`), and `Ed25519`, EdDSA
tokens (`JWTSigner.EdDSA`) and `Argon2id` through PHP's sodium extension, and the key/value store in memory
and in SQLite (`MemoryKVStore`, `SQLiteKVStore`; see [data.md](data.md#a-keyvalue-store)). PostgreSQL goes through PDO. SQLite needs
`extension=sqlite3` in `php.ini`, and Ed25519 and Argon2id `extension=sodium`. PHP has no threads, so nothing that
needs one is there.

RPC is there too, without sockets: contracts and handlers build as anywhere, the codec (`RPCCodecs`, `RPCPatch`,
`RPCMapPatch`) writes and reads the same bytes as every other target (and `KVCodecs.rpc` keeps a structure in the
key/value store in them), and a session runs over an `INetConnection`
that is not a socket, such as one of your own carrying frames however the application does. There are no sockets:
`NetConnection` and `NetHost` cannot open TCP, WebSocket or UDP, and `ServerSocket.isSupported` and
`DatagramSocket.isSupported` are false.

**An `Int` is 64 bits.** On PHP a Haxe `Int` is PHP's own integer, which does not wrap where a 32-bit one does:
`0x7FFFFFFF + 1` is 2147483648 there. CrossByte's hashes, random numbers, `ByteArray`, `BitWriter` and `BitReader`,
and RPC wrap where a 32-bit `Int` would, so they give the numbers and bytes every target does; arithmetic of your own
does not.

## The interpreter

Runtimes take turns rather than run at once, so a spread server is served correctly and no faster. There is no UDP
(`DatagramSocket.isSupported` is false), no secure random source, and no child processes: `NativeProcess` is not
supported, since the interpreter's process calls hold every thread while they wait.

**A TLS send waits for room.** The interpreter's sockets cannot be made non-blocking. A plain TCP send is kept from
waiting all the same: CrossByte asks the system first and hands it no more than it has room for, so what a slow peer
has not taken waits in CrossByte's buffer, where the output limits see it, as on the other targets. A TLS send writes
whole records and waits until the system has taken them, so a peer that reads slowly over TLS holds up the whole
runtime meanwhile.

**TLS 1.0 and 1.1 are accepted.** The interpreter's TLS has no lowest version to set, so a secure `Socket`, and
everything that dials through one, connects to a server that offers nothing newer than TLS 1.0 or 1.1. Natively, on
the jvm and on Node a connection takes TLS 1.2 at least, and such a server is refused.

**A `Float` that holds an `Int`.** The interpreter and Neko keep a `Float` given an `Int` (`var total:Float = 0`, or
an `Int` passed for a `Float` argument) an `Int` at run time, and add two of them in 32 bits: two billion plus two
billion is -294,967,296. Only a number written as a class field's initialiser (`var sent:Float = 0;`) is converted.
Start a total from a float literal (`0.0`). `+ 0.0` and `* 1.0` convert only a value typed `Int`: on a `Float` the compiler drops them, so convert
one with `/ 1`.

## HashLink and Neko

Both build and run the test suite on Windows and Linux.

**HashLink 1.13 or later, and say so.** Haxe 4.3 assumes HashLink 1.12 unless told otherwise, and
`crossbyte.utils.Random` uses `haxe.atomic`, which does not compile for anything older: the build stops inside the
standard library with "Atomic operations require HL 1.13+". Pass the version you run on:

```sh
haxe -lib crossbyte -D hl-ver=1.13.0 -main Main --hl main.hl
```

**The `.hdll` files, next to `hl`.** HashLink resolves every native a program was compiled with when it loads, not
when one is called, so a missing library stops the program before `main`. On Windows it says so in a dialog box,
which nobody will click on a service or a build machine. Which ones a program needs depends on what it compiles in:

| library | needed by |
| --- | --- |
| `ssl.hdll` | anything that uses the network, TLS or not: every socket type reaches `sys.ssl` |
| `fmt.hdll` | `haxe.crypto.Md5` and `Sha1` (the WebSocket handshake, TURN credentials) and `haxe.zip` |
| `sqlite.hdll` | `SQLiteConnection` |
| `mysql.hdll` | `MySQLConnection` |

The HashLink release for Windows ships all four. A Linux build from source makes them with
`make libhl hl fmt ssl sqlite mysql`, given mbedTLS, zlib, libpng, libturbojpeg, libvorbis and SQLite's headers. A
library a program never calls can be skipped with `HL_DISABLED_LIBS=sqlite,mysql` (HashLink 1.14): its functions then
throw when called rather than stopping the load.

**What is not there.** Neither target has a secure random source, so `SecureRandom.isSupported` is false and
everything that needs one refuses, saying so: `BCrypt.hash`, PKCE, WebSocket clients, STUN, TURN, ICE and WebRTC.
Both are IPv4 only. IPC and the libsodium, BLAKE3 and mbedTLS crypto are native only, and ALPN (so HTTP/2 over TLS)
and HTTP/3 are native or jvm.

A datagram socket's buffers cannot be sized (`DatagramSocket.bufferSizeSupported` is false: they read 0, and
setting them throws), so on macOS neither target sends a datagram past 9,216 bytes, the send buffer it starts with.
A datagram refused for its size is named so only past 65,527 bytes, since both report every failed send alike.

On Linux, HashLink polls its sockets through `select`, which cannot watch a descriptor numbered 1024 or above, and
HashLink has no poll natives to move to: a server there fails its polling once that many descriptors are open. Neko
polls through its own natives and is not held to it.

Neither has a monotonic clock, so `haxe.Timer.stamp()`, which everything in CrossByte waits and measures by, is the
time of day there: setting the system clock, or a virtual machine resyncing it, moves every timeout with it.

**TLS 1.0 and 1.1.** Neither target's TLS has a lowest version to set, so what a secure socket, client or server,
agrees to is what the TLS library underneath allows. HashLink's agrees to TLS 1.0 or 1.1 with a peer that offers
nothing newer, and so does Neko 2.3's `ssl.ndll`; Neko 2.4.1's refuses them, as native, jvm and Node connections
do. A server on either that must refuse them needs a proxy in front of it that does.

**Very wide anonymous RPC structures, on neko.** Neko's loader limits the locals one function may hold at once, and
refuses the whole program when one function exceeds it, before `main` runs. RPC reads an anonymous structure (a
typedef) into a local per field, so one of more than about a hundred fields is past the limit: declare it as a class
implementing `RPCStruct`, which is read into the object field by field and loads at any width RPC carries. Every
other target takes either.

**Half a surrogate pair, on HashLink.** A string can hold half of a surrogate pair on its own (a string cut in the
middle of an emoji does). A `ByteArray` writes one as U+FFFD, as every target does, and so do HTTP text responses,
which go through one. Everything else that turns text into UTF-8 there (WebSocket and data channel text, RPC string
values, JWTs, `FileStream`'s text writes, an HTTP client's text body) uses HashLink's own encoder, which takes the
character after a lone half into it, so that character is lost; only a lone half at the very end of a string is
caught. Finding them first would cost every string a pass, half again the time a long one takes to encode, so on
HashLink keep text that could hold one well formed before it reaches those: pair it, or replace the lone half with
U+FFFD.

**A listener kept as another function type, on HashLink.** A function passed where another function type is wanted
is wrapped there, and a function wrapped twice is not the one wrapped once. So a listener added as it was made and
removed through a copy kept as another type is not found, and stays: a lambda whose body returns a value (`e ->
count++`) added directly, then removed through a `Map<String, Event->Void>` or a field typed `Event->Void` that holds
it. Give the listener the type it is kept as where it is made (`var listener:Event->Void = e -> count++;`), add and
remove the same variable, or remove it by the `Subscription` that `on` answers with.

Neko's threads run at once but contend for its allocator: a server spread over runtimes answered 1.4 times as many
requests on two runtimes as on one, and no more on four.

**Neko's numbers and clock.** An `Int` there is 31 bits, and `Array.sort` is a native merge sort that takes a
comparator's answer too large for one as "less", so a comparator written as a subtraction of large values sorts
wrongly there; answer -1, 0 or 1. On Windows, `haxe.Timer.stamp()` is the time of day to the millisecond, moving once
a system tick, so two readings a few microseconds apart are usually equal.
