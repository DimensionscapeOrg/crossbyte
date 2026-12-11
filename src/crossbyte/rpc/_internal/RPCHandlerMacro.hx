package crossbyte.rpc._internal;

#if macro
import crossbyte.rpc._internal.RPCContractMacroTools;
import crossbyte.rpc._internal.RPCKinds;
import haxe.macro.Context;
import haxe.macro.Expr;
import haxe.macro.Type;

using haxe.macro.Tools;

class RPCHandlerMacro {
	static inline final DIRECT_SWITCH_MAX_METHODS:Int = 8;

	// The most methods a handler's decoders are inlined into its dispatch
	// for; past it each is a call of its own. Natively every inlined
	// decoder's locals and handlers take room in dispatch's own frame, and a
	// handler of 300 methods ended the process at its first call.
	static inline final INLINED_DECODERS_MAX:Int = 32;

	// On a generated dispatch(): the signature of every method it dispatches,
	// for a handler that extends this one to dispatch as well. Read from here,
	// untyped, and never from the parent's fields: following a parent method's
	// type during the child's build types that method there and then (body
	// and all, when it declares no return type) before the classes it uses
	// have finished building, and the error that comes of it names a field
	// that is really there.
	static inline final DISPATCHED_META:String = ":rpcDispatched";

	/** A frame's length, flags and op (`RPCWire.MIN_PAYLOAD_LEN`), and a varint request id at its longest. **/
	static inline final FRAME_HEAD:Int = 4 + 5 + 5;

	// A method's call policy: its rate limit and the most bytes its
	// arguments may take, on the method or, for every method without one,
	// on the handler class. See RPCHandler.
	static inline final LIMIT_META:String = ":rpcLimit";
	static inline final LIMIT_USAGE:String = "@:rpcLimit takes named values: @:rpcLimit(calls = 10, seconds = 1, bytes = 4096, byAddress = aRateLimiterField)";

	public static function build():Array<Field> {
		var fields = Context.getBuildFields();
		var methods = new Array<MethodInfo>();
		// The handler classes between this one and RPCHandler, nearest first.
		final ancestors = handlerAncestors();
		// What the nearest one's generated dispatch answers, as it recorded it.
		final dispatchedByAncestors = inheritedMethods(ancestors);
		final contractMethods = RPCContractMacroTools.getImplementedContractMethods(":rpcContract");
		final manualRpcFields = fields.filter(field -> field.name != "new" && field.meta != null && field.meta.filter(m -> m.name == ":rpc").length > 0);
		final dispatchField = findField(fields, "dispatch");
		final usesManualDispatch = dispatchField != null;
		// Every handler answers `ping`; one is made for the first class in a
		// line of them that has none, since one made again in a subclass
		// would be a field redefined without `override`.
		final needsPing = findField(fields, "ping") == null && ancestorField(ancestors, "ping") == null;

		// The kind of session it serves, checked as a session takes it.
		for (field in kindFields()) {
			fields.push(field);
		}

		if (usesManualDispatch) {
			if (contractMethods != null) {
				Context.error("Do not mix @:rpcContract with a hand-written dispatch() implementation in the same RPC handler.", dispatchField.pos);
			}
			if (manualRpcFields.length > 0) {
				Context.error("Do not mix field-level @:rpc methods with a hand-written dispatch() implementation in the same RPC handler.",
					manualRpcFields[0].pos);
			}
			// Applied by the generated dispatch, which this handler has none of.
			final limitAt:Null<Position> = limitMetaPos(fields);
			if (limitAt != null) {
				Context.error("@:rpcLimit is applied by a generated dispatch(), and this RPC handler writes its own: check the limits in it, or in beforeCall.",
					limitAt);
			}
			if (needsPing) {
				injectPing(fields);
			}
			return fields;
		}

		if (needsPing) {
			injectPing(fields);
		}

		if (contractMethods != null) {
			RPCContractMacroTools.requireExtends(":rpcContract", "crossbyte.rpc.RPCHandler");
			if (manualRpcFields.length > 0) {
				Context.error("Do not mix @:rpcContract with field-level @:rpc methods in the same class.", manualRpcFields[0].pos);
			}
			requireNoContractLimits(Context.getLocalClass().get().interfaces[0].t.get());

			for (method in contractMethods) {
				if (RPCContractMacroTools.isReservedSystemMethod(method.name)) {
					Context.error(RPCContractMacroTools.reservedSystemMethodMessage(method.name), method.pos);
				}

				final implementation = findField(fields, method.name);
				if (implementation == null) {
					// Implemented by a handler this one extends, as a reusable
					// contract's reusable handler does.
					final inherited = ancestorField(ancestors, method.name);
					if (inherited == null) {
						Context.error("RPC handler is missing implementation for contract method '" + method.name + "'. Built-in system methods such as ping() stay on RPCHandler and should not appear in the shared contract.", method.pos);
					}
					// Checked against what the ancestor recorded when it answers
					// it too. When it does not, the call made to it below is
					// typed as any call is, after the build.
					final recorded = findMethod(dispatchedByAncestors, method.name);
					if (recorded != null) {
						requireSameSignature(recorded, method.name, method.args, method.ret);
					}
					methods.push({
						idx: -1,
						name: method.name,
						pos: inherited.pos,
						args: method.args,
						ret: method.ret,
						op: method.op
					});
					continue;
				}

				switch (implementation.kind) {
					case FFun(fn):
						if (fn.args.length != method.args.length) {
							Context.error("RPC handler method '" + method.name + "' must declare " + method.args.length + " arguments.", implementation.pos);
						}

						for (i in 0...method.args.length) {
							final expected = method.args[i];
							final actual = fn.args[i];
							if (RPCContractMacroTools.isReused(actual) && !RPCContractMacroTools.isReused(expected)) {
								expected.meta = (expected.meta != null ? expected.meta : []).concat([{name: RPCContractMacroTools.REUSE_META, params: [], pos: implementation.pos}]);
							}
							actual.opt = expected.opt;
							if (actual.type == null) {
								actual.type = expected.type;
							} else if (!sameType(actual.type, expected.type, implementation.pos)) {
							Context.error("RPC handler argument type mismatch for '" + method.name + "." + actual.name + "'. Handler argument types must match the shared contract.", implementation.pos);
						}
					}

					final expectedRet = method.ret;
					if (fn.ret == null) {
						fn.ret = expectedRet;
					} else if (!sameType(fn.ret, expectedRet, implementation.pos)) {
						Context.error("RPC handler return type mismatch for '" + method.name + "'. Handler method signatures must match the shared contract directly.", implementation.pos);
					}

						methods.push({
							idx: -1,
							name: method.name,
							pos: implementation.pos,
							args: method.args,
							ret: expectedRet,
							op: method.op
						});
					default:
						Context.error("RPC handler contract method '" + method.name + "' must be implemented as a function.", implementation.pos);
				}
			}
		} else {
			for (f in fields) {
				if (f.name != "new" && ((f.meta != null && f.meta.filter(m -> m.name == ":rpc").length > 0) || f.name == "ping")) {
					switch f.kind {
						case FFun(fn):
							// Its answer is encoded as its return type, which is not
							// known until the method is typed, after this build. Left
							// undeclared it would be taken for Void, and the answer
							// never sent.
							if (fn.ret == null && returnsValue(fn.expr)) {
								Context.error("RPC method '" + f.name + "' returns a value, so it must declare its return type.", f.pos);
							}
							methods.push({
								idx: -1,
								name: f.name,
								pos: f.pos,
								args: fn.args,
								ret: fn.ret != null ? fn.ret : macro :Void,
								op: RPCContractMacroTools.opOfMethod(f.name, fn.args, answerOf(fn.ret, f.pos), f.pos)
							});
						default:
							Context.error("Field " + f.name + " is @:rpc but not a function", f.pos);
					}
				}
			}
		}

		// What the handlers this one extends answered, it answers too: the
		// nearest one's dispatch records every method it took over from its own.
		for (inherited in dispatchedByAncestors) {
			if (!hasMethod(methods, inherited.name)) {
				methods.push(inherited);
			}
		}

		// A contract does not declare `ping`, so this class's own is added
		// here. An ancestor's came in above: every generated dispatch answers
		// `ping`, and names it with the rest.
		if (!hasMethod(methods, "ping")) {
			final own = findField(fields, "ping");
			if (own != null) {
				switch (own.kind) {
					case FFun(fn):
						methods.push({
							idx: -1,
							name: "ping",
							pos: own.pos,
							args: fn.args,
							ret: fn.ret != null ? fn.ret : macro :Void,
							op: RPCOps.opOf("ping")
						});
					default:
				}
			}
		}

		// A limit on anything but a method this handler answers would be
		// ignored.
		for (field in fields) {
			if (field.meta != null && field.meta.filter(m -> m.name == LIMIT_META).length > 0 && (field.name == "ping" || !hasMethod(methods, field.name))) {
				Context.error(field.name == "ping" ? "ping, the heartbeat, takes no @:rpcLimit." : "@:rpcLimit is for a method this RPC handler answers: an @:rpc method, or one of its contract's.",
					field.pos);
			}
		}

		if (methods.length == 0) {
			return fields;
		}
		// The ops dispatch answers, each a method's: its own, and for a method
		// with an answer also the op of a one-way call to it, which has none
		// in its signature: run as usual, its answer sent nowhere.
		final entries = new Array<DispatchEntry>();
		for (method in methods) {
			entries.push({op: method.op, method: method});
			final oneWay:Int = method.name == "ping" ? method.op : RPCContractMacroTools.opOfMethod(method.name, method.args, null, method.pos);
			if (oneWay != method.op) {
				entries.push({op: oneWay, method: method});
			}
		}
		final n:Int = entries.length;
		RPCContractMacroTools.requireDistinctOps([for (entry in entries) {name: entry.method.name, op: entry.op, pos: entry.method.pos}], true);

		final tag = classTag();
		// `@:reuse` on the handler class: every structure, array and map
		// argument of every method it reads.
		final reuseAll:Bool = Context.getLocalClass().get().meta.has(RPCContractMacroTools.REUSE_META);
		// Hooks cost a handler nothing unless it, or a handler it extends,
		// overrides them: only then are the calls generated at all.
		final callsBefore = findField(fields, "beforeCall") != null || ancestorField(ancestors, "beforeCall") != null;
		final callsAfter = findField(fields, "afterCall") != null || ancestorField(ancestors, "afterCall") != null;
		final inheritedDispatch = ancestorField(ancestors, "dispatch");
		if (inheritedDispatch != null && !inheritedDispatch.meta.has(DISPATCHED_META)) {
			Context.error("This RPC handler extends one whose dispatch() is written by hand, which this one's generated dispatch would replace. Write this one's dispatch() too.", Context.currentPos());
		}

		var newFields:Array<Field> = [];
		// By how many methods, not how many ops.
		final usePerfectHash = (methods.length > DIRECT_SWITCH_MAX_METHODS);

		if (usePerfectHash) {
			var mVal = n;

			function h1(op:Int):Int {
				var x = op;
				x ^= (x >>> 16);
				x = crossbyte.utils.Hash.mul32(x, 0x7feb352d);
				x ^= (x >>> 15);
				x = crossbyte.utils.Hash.mul32(x, 0x846ca68b);
				x ^= (x >>> 16);
				x &= 0x7fffffff;
				return x % mVal;
			}

			function h2(op:Int, d:Int):Int {
				var x = op + crossbyte.utils.Hash.mul32(d, 0x9e3779b9);
				x ^= (x >>> 17);
				x = crossbyte.utils.Hash.mul32(x, 0xed5ad4bb);
				x ^= (x >>> 11);
				x = crossbyte.utils.Hash.mul32(x, 0xac4c1b51);
				x ^= (x >>> 15);
				x = crossbyte.utils.Hash.mul32(x, 0x31848bab);
				x ^= (x >>> 14);
				x &= 0x7fffffff;
				return x % n;
			}

			var buckets = [for (_ in 0...mVal) new Array<Int>()];
			for (i in 0...n) {
				buckets[h1(entries[i].op)].push(i);
			}
			buckets.sort((a, b) -> b.length - a.length);

			var G = new Array<Int>();
			G.resize(mVal);
			for (i in 0...mVal) {
				G[i] = -1;
			}

			var T = new Array<Int>();
			T.resize(n);
			for (i in 0...n) {
				T[i] = -1;
			}

			var used = new Array<Bool>();
			used.resize(n);
			for (i in 0...n) {
				used[i] = false;
			}

			for (bucket in buckets) {
				if (bucket.length == 0) {
					continue;
				}

				var b = h1(entries[bucket[0]].op);
				var d = 0;
				while (true) {
					var ok = true;
					var slots = new Array<Int>();

					for (id in bucket) {
						var slot = h2(entries[id].op, d);
						if (used[slot] || slots.indexOf(slot) != -1) {
							ok = false;
							break;
						}
						slots.push(slot);
					}

					if (ok) {
						G[b] = d;
						for (i in 0...bucket.length) {
							var id = bucket[i];
							var slot = slots[i];
							used[slot] = true;
							T[slot] = id;
						}
						break;
					}

					d++;
					if (d > 1 << 22) {
						Context.error("Failed to build perfect hash (unexpected).", Context.currentPos());
					}
				}
			}

			newFields.push(makeIntArray("RPC_G", G));
			newFields.push(makeIntArray("RPC_T", T));
			newFields.push(makeIntArray("RPC_OPS", entries.map(entry -> entry.op)));

			newFields.push({
				name: "RPC_M",
				access: [APrivate, AStatic, AInline],
				kind: FVar(macro :Int, macro $v{mVal}),
				pos: Context.currentPos()
			});

			newFields.push({
				name: "RPC_N",
				access: [APrivate, AStatic, AInline],
				kind: FVar(macro :Int, macro $v{n}),
				pos: Context.currentPos()
			});
		}

		// Each method's limits, and a bucket in the session's state for each
		// one with a rate limit. A method with none is generated as it was.
		final limits:Array<Null<CallLimit>> = [];
		var slots:Int = 0;
		for (method in methods) {
			final limit:Null<CallLimit> = limitOf(method, fields, ancestors);
			if (limit != null && limit.calls > 0) {
				limit.slot = slots++;
			}
			limits.push(limit);
		}

		final reused:Array<ReusedArg> = [];
		for (i in 0...methods.length) {
			newFields.push(makeDecoder(methods[i], tag, callsBefore, callsAfter, methods.length <= INLINED_DECODERS_MAX, reused, reuseAll, limits[i],
				slots));
		}
		if (reused.length > 0) {
			newFields.push(reuseHolder(tag, reused));
		}

		newFields.push(makeDispatcher(methods, entries, usePerfectHash, tag, inheritedDispatch != null));
		newFields.push(methodNameField(entries));
		// What a hello says this handler answers: each method by its own op,
		// as a commands class calls it, `ping` aside.
		newFields.push(RPCCommandMacro.fingerprintField([for (method in methods) if (method.name != "ping") method.op]));

		final all = fields.concat(newFields);
		RPCContractMacroTools.requireJvmSize(all, "RPC handler");
		return all;
	}

	/**
		For a handler that names the commands of the sessions it serves
		(`extends RPCHandler<ListenerCommands, Player>`), what tells a session
		whether its commands are of that class: its `session` is cast to
		that kind, so a session with other commands would hand it a stub that
		is not there. Nothing for a handler that names none, or names a type
		parameter of its own, which serves any.

		Read from the class this one extends directly; a handler further down
		inherits the check. Resolving the parameter's class types nothing.
	**/
	static function kindFields():Array<Field> {
		final superClass = Context.getLocalClass().get().superClass;
		if (superClass == null) {
			return [];
		}
		final parent = superClass.t.get();
		if (parent.pack.join(".") != "crossbyte.rpc" || parent.name != "RPCHandler" || superClass.params.length == 0) {
			return [];
		}
		final commands:ClassType = switch (superClass.params[0]) {
			case TInst(ref, _):
				final type = ref.get();
				switch (type.kind) {
					case KTypeParameter(_): return [];
					case _: type;
				}
			case _:
				return [];
		};
		final module:Array<String> = commands.module.split(".");
		final path:Array<String> = commands.isPrivate ? [commands.name] : (module[module.length - 1] == commands.name ? module : module.concat([commands.name]));
		final name:String = commands.pack.concat([commands.name]).join(".");
		final pos = Context.currentPos();
		return [
			{
				name: "__rpc_serves",
				access: [APublic, AOverride],
				meta: [{name: ":noCompletion", params: [], pos: pos}],
				kind: FFun({
					args: [{name: "commands", type: macro :crossbyte.rpc.RPCCommands}],
					ret: macro :Bool,
					expr: macro return Std.isOfType(commands, $p{path})
				}),
				pos: pos
			},
			{
				name: "__rpc_servesName",
				access: [APublic, AOverride],
				meta: [{name: ":noCompletion", params: [], pos: pos}],
				kind: FFun({
					args: [],
					ret: macro :String,
					expr: macro return $v{name}
				}),
				pos: pos
			}
		];
	}

	/** `__rpc_methodName`: what the profiler calls each op. **/
	static function methodNameField(entries:Array<DispatchEntry>):Field {
		final pos = Context.currentPos();
		final cases:Array<Case> = [for (entry in entries) {values: [macro $v{entry.op}], expr: macro $v{entry.method.name}}];
		return {
			name: "__rpc_methodName",
			access: [APublic, AOverride],
			meta: [{name: ":noCompletion", params: [], pos: pos}],
			kind: FFun({
				args: [{name: "op", type: macro :Int}],
				ret: macro :String,
				expr: {expr: EReturn({expr: ESwitch(macro op, cases, macro super.__rpc_methodName(op)), pos: pos}), pos: pos}
			}),
			pos: pos
		};
	}

	static function makeIntArray(name:String, data:Array<Int>):Field {
		// On the jvm read from one string as the class loads: an array
		// literal there is some nine bytes of the class's initializer an
		// element, which past 32 KB fails to load (a handler of some 600
		// methods).
		var arr:Expr = Context.defined("jvm") ? macro crossbyte.rpc._internal.RPCOps.intsOf($v{data.join(",")}) : macro [$a{data.map(v -> macro $v{v})}];
		return {
			name: name,
			access: [APrivate, AStatic],
			kind: FVar(macro :Array<Int>, arr),
			pos: Context.currentPos()
		};
	}

	static inline function decoderName(tag:String, method:String):String {
		return "__rpc_decode_call_" + tag + "_" + method;
	}

	/**
		What a session keeps for this handler's calls (see `RPCHandler.__rpc_reuse`):
		a class of one field for each argument read into what is kept, made
		with them all, and the override that makes it.
	**/
	static function reuseHolder(tag:String, reused:Array<ReusedArg>):Field {
		final pos = Context.currentPos();
		final pack:Array<String> = ["crossbyte", "rpc", "_internal", "codec"];
		final name:String = holderName(tag);
		final init:Array<Expr> = [];
		final fields:Array<Field> = [];
		// Set while a call reads into it and runs: a call arriving inside
		// it (over a connection that delivers at once) reads into one of
		// its own, so the outer call's are still its own.
		fields.push({name: "__busy", access: [APublic], kind: FVar(macro :Bool, macro false), pos: pos});
		for (arg in reused) {
			fields.push({name: arg.field, access: [APublic], kind: FVar(arg.type, null), pos: pos});
			init.push(macro $i{arg.field} = ${arg.make});
		}
		fields.push({name: "new", access: [APublic], kind: FFun({args: [], ret: null, expr: macro $b{init}}), pos: pos});
		if (!RPCStructs.exists(pack.concat([name]).join("."))) {
			Context.defineType({
				pack: pack,
				name: name,
				pos: pos,
				meta: [{name: ":noCompletion", params: [], pos: pos}],
				kind: TDClass(),
				fields: fields
			}, Context.getLocalModule());
		}
		final path:TypePath = {pack: pack, name: name};
		return {
			name: "__rpc_newReuse",
			access: [APublic, AOverride],
			meta: [{name: ":noCompletion", params: [], pos: pos}],
			kind: FFun({args: [], ret: macro :Any, expr: macro return new $path()}),
			pos: pos
		};
	}

	/** The holder class of a handler class's kept arguments: one name per handler, whatever its path. **/
	static function holderName(tag:String):String {
		return "H" + StringTools.hex(crossbyte.utils.Hash.fnv1a32(haxe.io.Bytes.ofString(tag)), 8) + "_" + (tag.length > 40 ? tag.substr(tag.length - 40) : tag);
	}

	static function makeDecoder(m:MethodInfo, tag:String, callsBefore:Bool, callsAfter:Bool, mayInline:Bool, reused:Array<ReusedArg>, reuseAll:Bool,
			limit:Null<CallLimit>, slots:Int):Field {
		var stmts:Array<Expr> = [];
		var paramExprs:Array<Expr> = [];
		final reads:Array<Expr> = [];
		// This method's arguments read into what the session keeps.
		final mine:Array<ReusedArg> = [];
		var holderType:Null<ComplexType> = null;

		// Each argument a local, read into below.
		for (i in 0...m.args.length) {
			var a = m.args[i];
			if (a.type == null) {
				Context.error("RPC arg '" + a.name + "' must be typed", m.pos);
			}

			var local = "__a" + i;
			stmts.push({
				expr: EVars([
					{
						name: local,
						type: localTypeForArg(a),
						expr: zeroForArg(a, m.pos)
					}
				]),
				pos: m.pos
			});
			final kind = a.type == null ? null : RPCKinds.of(unwrapNull(a.type), m.pos);
			// A patch always; anything else marked @:reuse, or of a handler
			// marked so, when it is a structure, an array or a map.
			final reuse:Null<RPCReuse> = kind == null ? null : (kind.reuse != null ? kind.reuse : (RPCContractMacroTools.isReused(a) ? RPCPatches.reuseOf(kind,
				'argument ${a.name} of ${m.name}', true, m.pos) : (reuseAll ? RPCPatches.reuseOf(kind, 'argument ${a.name} of ${m.name}', false, m.pos) : null)));
			if (reuse != null) {
				// Read into what the session keeps for it, valid during the call.
				final field:String = "r_" + m.name + "_" + i;
				final held:ReusedArg = {field: field, type: reuse.type, make: reuse.make, poison: reuse.poison, local: local};
				reused.push(held);
				mine.push(held);
				final holderPath:ComplexType = TPath({pack: ["crossbyte", "rpc", "_internal", "codec"], name: holderName(tag)});
				// Made fresh each call under -D crossbyte_fresh_events, which a
				// handler keeping one shows; else the session's, valid during the call.
				final readInto:Expr = Context.defined("crossbyte_fresh_events") ? reuse.readInto(macro input, macro this.this_frameEnd,
					reuse.make) : macro __held.$field = ${reuse.readInto(macro input, macro this.this_frameEnd, macro __held.$field)};
				final isOpt:Bool = a.opt || RPCContractMacroTools.isNullable(a.type, m.pos);
				holderType = holderPath;
				reads.push(macro $i{local} = ${isOpt ? macro(input.readByte() != 0 ? $readInto : null) : readInto});
			} else {
				reads.push(macro $i{local} = $e{readerForArg(a, m.pos)});
			}
			paramExprs.push({expr: EConst(CIdent(local)), pos: m.pos});
		}
		// Read whole and within the frame, or the frame is not sound: what an
		// argument read past its end came from the frame after it.
		reads.push(macro crossbyte.rpc._internal.RPCWire.requireWithin(input, this.this_frameEnd));

		// Through `this`: a method named as one of the decoder's own
		// parameters (`input`, `requestId`) would otherwise be that parameter.
		var callTarget:Expr = {expr: EField({expr: EConst(CIdent("this")), pos: m.pos}, m.name), pos: m.pos};
		var callExpr:Expr = {expr: ECall(callTarget, paramExprs), pos: m.pos};
		var callStmts:Array<Expr> = [];
		final op:Expr = macro $v{m.op};
		final name:Expr = macro $v{m.name};

		// Arguments that do not read are a call this side cannot take, not a
		// connection that has to end: the frame carries its length, so the next
		// begins where it says. A request is answered so.
		stmts.push(macro var __read:Bool = false);
		stmts.push(macro try {
			$b{reads};
			__read = true;
		} catch (__error:Dynamic) {
			this.__rpc_unreadable($op, requestId, __error);
		});
		final run:Array<Expr> = [];

		final later:Null<ComplexType> = futurePayload(m.ret, m.pos);
		if (later != null) {
			run.push(laterCall(m, later, callExpr, callsAfter));
		} else if (isVoid(m.ret)) {
			callStmts.push(callExpr);
		} else {
			requireAnswerKind(m.ret, m);
			callStmts.push({
				expr: EVars([{name: "__result", type: m.ret, expr: callExpr}]),
				pos: m.pos
			});
			var sendResponse = sendResponseExpr(m.op, macro requestId, macro __result, m.ret, m.pos);
			callStmts.push(macro {
				if (requestId != 0) {
					$e{sendResponse};
				}
			});
		}

		if (later == null) {
			// The arguments are read above, outside this: a frame that does not
			// decode is the peer's, and is answered so. What the method throws
			// once they have (or its answer failing to encode) is this side's,
			// and becomes an error answer instead; see `__rpc_fail`.
			var guarded:Expr = {expr: EBlock(callStmts), pos: m.pos};
			if (callsAfter) {
				run.push(macro var __failure:Null<haxe.Exception> = null);
				run.push(macro try $e{guarded} catch (__error:haxe.Exception) {
					__failure = __error;
					this.__rpc_fail($op, $name, requestId, __error);
				});
				run.push(macro try {
					this.afterCall($name, requestId, __failure);
				} catch (__error:haxe.Exception) {
					this.__rpc_report($op, $name, __error);
				});
			} else {
				run.push(macro try $e{guarded} catch (__error:haxe.Exception) {
					this.__rpc_fail($op, $name, requestId, __error);
				});
			}
		}
		if (holderType != null) {
			// What the session keeps, taken before the reads and given back
			// once the call has run; one of its own for a call inside one.
			final held:ComplexType = holderType;
			stmts.unshift(macro {
				__held = cast this.__rpc_reuse();
				if (__held.__busy) {
					__held = cast this.__rpc_newReuse();
				}
				__held.__busy = true;
			});
			stmts.unshift(macro var __held:$held = null);
		}
		stmts.push(macro if (__read) $b{run});
		if (holderType != null) {
			stmts.push(macro __held.__busy = false);
		}
		// Under -D crossbyte_check_events, what was kept for the call is
		// garbage once it returns: a handler keeping it shows at once.
		if (Context.defined("crossbyte_check_events")) {
			for (held in mine) {
				if (held.poison != null) {
					final value:Expr = macro $i{held.local};
					stmts.push(macro if (__read && $value != null) ${held.poison(value)});
				}
			}
		}

		var body:Expr = {expr: EBlock(stmts), pos: m.pos};

		// Asked before a byte of the arguments is read, so a call refused
		// for its size costs nothing to refuse. Refused, the frame is simply
		// passed over; the loop reading it moves to the next either way. No
		// early return: these are inlined into dispatch.
		if (callsBefore) {
			final run:Expr = body;
			body = macro {
				var __refusal:Null<crossbyte.rpc.RPCError> = null;
				var __runs:Bool = true;
				try {
					__refusal = this.beforeCall($name, requestId, this.this_frameEnd - input.position);
				} catch (__error:haxe.Exception) {
					__runs = false;
					this.__rpc_fail($op, $name, requestId, __error);
				}
				if (__runs && __refusal != null) {
					__runs = false;
					this.__rpc_refuse($op, requestId, __refusal);
				}
				if (__runs) {
					$run;
				}
			};
		}

		// Before beforeCall, and before a byte of the arguments is read: its
		// size first, so a call refused for it spends none of its rate.
		if (limit != null) {
			body = limited(body, limit, slots, macro $v{m.op});
		}

		final args:Array<FunctionArg> = [
			{name: "input", type: macro :crossbyte.io.ByteArrayInput},
			{name: "requestId", type: macro :Int}
		];
		// On the jvm a static method, taking the handler, where it can be: an
		// instance method each would make the jvm's `_hx_getField` grow with
		// every method, and a handler of some 300 fail to load.
		final self:Null<ComplexType> = Context.defined("jvm") ? RPCContractMacroTools.selfType() : null;
		if (self != null) {
			return {
				name: decoderName(tag, m.name),
				access: [APrivate, AStatic],
				kind: FFun({
					ret: macro :Void,
					args: [({name: "__self", type: self} : FunctionArg)].concat(args),
					expr: RPCContractMacroTools.asStatic(body)
				}),
				pos: m.pos
			};
		}
		return {
			name: decoderName(tag, m.name),
			// Inlined into dispatch, the call it would cost saved, when it is
			// small: numbers, strings and bytes. One that reads or answers an
			// array or a structure is a call of its own, where its code would
			// make dispatch larger for every method: natively a one-Int
			// call to a contract with arrays in it takes 54 ns with them inlined, 40 without.
			// On the jvm never: there each inlined decoder is about 1.4 KB of
			// bytecode, and Haxe's jvm backend writes a method's branches with
			// 16-bit offsets, so a dispatch past 32 KB (a handler of some 23
			// methods) fails to load with a VerifyError.
			access: !mayInline || carriesCompound(m) || Context.defined("jvm") ? [APrivate] : [APrivate, AInline],
			kind: FFun({
				ret: macro :Void,
				args: [
					{name: "input", type: macro :crossbyte.io.ByteArrayInput},
					{name: "requestId", type: macro :Int}
				],
				expr: body
			}),
			pos: m.pos
		};
	}

	/** Whether a method's arguments or answer include a kind made of others: an array, a structure. **/
	static function carriesCompound(m:MethodInfo):Bool {
		for (arg in m.args) {
			final kind = arg.type == null ? null : RPCKinds.of(unwrapNull(arg.type), m.pos);
			if (kind != null && kind.compound) {
				return true;
			}
		}
		final answer:Null<ComplexType> = answerOf(m.ret, m.pos);
		if (answer != null) {
			final kind = RPCKinds.of(unwrapNull(answer), m.pos);
			return kind != null && kind.compound;
		}
		return false;
	}

	/**
		The call to a method that answers with a `Future<T>`: sent at once if
		the future is complete when the method returns, as a plain call's
		answer is (nothing registered, nothing allocated), and otherwise
		settled by `__rpc_later` once it completes. What the method throws is
		answered as any throw is. Refused first, as `beforeCall` refuses, when
		the session already has `maxCallsWaiting` calls waiting.

		`__answered` rather than a second look at the future: one that
		completes on another thread between the two would be answered by
		neither. And the look is `__stateNow`, under the future's lock: read
		plainly, a future completing on another thread can show `succeeded`
		before its `result`, and the answer sent would be the stale one.
	**/
	static function laterCall(m:MethodInfo, payload:ComplexType, callExpr:Expr, callsAfter:Bool):Expr {
		requireAnswerKind(payload, m);
		final op:Expr = macro $v{m.op};
		final name:Expr = macro $v{m.name};
		final futureType:ComplexType = TPath({pack: ["crossbyte"], name: "Future", params: [TPType(payload)]});
		final sendNow = sendResponseExpr(m.op, macro requestId, macro __result, payload, m.pos);
		// On the session the call came from, which `__rpc_later` kept and
		// hands back: by then this handler may be running another's call.
		final sendLater = sendResponseExpr(m.op, macro requestId, macro __value, payload, m.pos, macro __session);
		final noFuture:Expr = macro $v{"RPC handler method '" + m.name + "' answered with no future"};
		final after:Expr = callsAfter ? macro try {
			this.afterCall($name, requestId, __failure);
		} catch (__error:haxe.Exception) {
			this.__rpc_report($op, $name, __error);
		} : macro {};

		return macro if (this.__rpc_mayWait($op, requestId)) {
			var __future:$futureType = null;
			var __failure:Null<haxe.Exception> = null;
			var __answered:Bool = false;
			try {
				__future = $callExpr;
				if (__future == null) {
					throw $noFuture;
				}
				if (__future.__stateNow() == 1) {
					__answered = true;
					if (requestId != 0) {
						var __result:$payload = __future.result;
						$sendNow;
					}
				}
			} catch (__error:haxe.Exception) {
				__failure = __error;
				__answered = true;
				this.__rpc_fail($op, $name, requestId, __error);
			}
			if (__answered) {
				$after;
			} else {
				this.__rpc_later($op, $name, requestId, __future, function(__session:crossbyte.rpc.RPCSession<Dynamic, Dynamic>, __value:$payload):Void {
					$sendLater;
				}, $v{callsAfter});
			}
		};
	}

	/**
		What a method returning `ret` is answered with, for its signature:
		`null` for `Void`, which is one-way, and `T` for a future of `T`.
	**/
	static function answerOf(ret:Null<ComplexType>, pos:Position):Null<ComplexType> {
		if (ret == null || isVoid(ret)) {
			return null;
		}
		final later:Null<ComplexType> = futurePayload(ret, pos);
		return later != null ? later : ret;
	}

	/**
		`T` when `ct` is `crossbyte.Future<T>`, or a future of its own such as
		`RPCResponse<T>`: a method returning one answers later, with a `T`.
		Resolving the type path types no method.
	**/
	static function futurePayload(ct:Null<ComplexType>, pos:Position):Null<ComplexType> {
		if (ct == null) {
			return null;
		}
		final resolved:Null<Type> = try Context.resolveType(ct, pos) catch (_:Dynamic) null;
		if (resolved == null) {
			return null;
		}
		return switch (Context.follow(resolved)) {
			case TInst(ref, [payload]) if (isFuture(ref.get())):
				RPCContractMacroTools.fullComplexType(payload);
			case _:
				null;
		}
	}

	static function isFuture(type:ClassType):Bool {
		var current:Null<ClassType> = type;
		while (current != null) {
			if (current.name == "Future" && current.pack.join(".") == "crossbyte") {
				return true;
			}
			current = current.superClass != null ? current.superClass.t.get() : null;
		}
		return false;
	}

	/** The call to a decoder: static on the jvm (see `makeDecoder`), where it can be. **/
	static function decoderCall(fname:String):Expr {
		return Context.defined("jvm") && RPCContractMacroTools.selfType() != null ? macro $i{fname}(this, input, requestId) : macro this.$fname(input,
			requestId);
	}

	static function makeDispatcher(methods:Array<MethodInfo>, entries:Array<DispatchEntry>, usePerfectHash:Bool, tag:String, overridesInherited:Bool):Field {
		// Never inline: it is reached through RPCHandler's abstract dispatch()
		// in any case, and a subclass must be able to override it.
		final access:Array<Access> = overridesInherited ? [APublic, AOverride] : [APublic];
		final meta:Metadata = [
			{
				name: DISPATCHED_META,
				params: [for (method in methods) signatureOf(method)],
				pos: Context.currentPos()
			}
		];

		if (!usePerfectHash) {
			final cases = new Array<Case>();
			for (method in methods) {
				final fname = decoderName(tag, method.name);
				cases.push({
					values: [for (entry in entries) if (entry.method == method) macro $v{entry.op}],
					expr: macro {
						$e{decoderCall(fname)};
					}
				});
			}

			return {
				name: "dispatch",
				access: access,
				meta: meta,
				kind: FFun({
					ret: macro :Void,
					args: [
						{name: "op", type: macro :Int},
						{name: "input", type: macro :crossbyte.io.ByteArrayInput},
						{name: "requestId", type: macro :Int}
					],
					expr: {
						// A method this handler has not got: answered so, not thrown.
						expr: ESwitch(macro op, cases, macro this.__rpc_unknown(op, requestId)),
						pos: Context.currentPos()
					}
				}),
				pos: Context.currentPos()
			};
		}

		var cases = new Array<Case>();
		for (i in 0...entries.length) {
			var fname = decoderName(tag, entries[i].method.name);
			cases.push({
				values: [macro $v{i}],
				expr: macro {
					$e{decoderCall(fname)};
					return;
				}
			});
		}
		var defaultExpr:Expr = macro this.__rpc_unknown(op, requestId);

		var switchExpr:Expr = {
			expr: ESwitch(macro id, cases, defaultExpr),
			pos: Context.currentPos()
		};

		var body = macro {
			var b = (function(op:Int) {
				var x = op;
				x ^= (x >>> 16);
				x = crossbyte.utils.Hash.mul32(x, 0x7feb352d);
				x ^= (x >>> 15);
				x = crossbyte.utils.Hash.mul32(x, 0x846ca68b);
				x ^= (x >>> 16);
				x &= 0x7fffffff;
				return x % RPC_M;
			})(op);

			var d = RPC_G[b];
			var idx = (function(op:Int, d:Int) {
				var y = op + crossbyte.utils.Hash.mul32(d, 0x9e3779b9);
				y ^= (y >>> 17);
				y = crossbyte.utils.Hash.mul32(y, 0xed5ad4bb);
				y ^= (y >>> 11);
				y = crossbyte.utils.Hash.mul32(y, 0xac4c1b51);
				y ^= (y >>> 15);
				y = crossbyte.utils.Hash.mul32(y, 0x31848bab);
				y ^= (y >>> 14);
				y &= 0x7fffffff;
				return y % RPC_N;
			})(op, d);
			var id = RPC_T[idx];
			if (id < 0 || RPC_OPS[id] != op) {
				this.__rpc_unknown(op, requestId);
				return;
			}

			$e{switchExpr};
		};

		return {
			name: "dispatch",
			access: access,
			meta: meta,
			kind: FFun({
				ret: macro :Void,
				args: [
					{name: "op", type: macro :Int},
					{name: "input", type: macro :crossbyte.io.ByteArrayInput},
					{name: "requestId", type: macro :Int}
				],
				expr: body
			}),
			pos: Context.currentPos()
		};
	}

	// ---------------------------------------------------------- call limits

	/**
		`body`, a decoder's, behind its method's limits: the size of its
		arguments against `bytes`, compared with what is left of the frame
		and so read nowhere, and then its rate, a token from the session's
		bucket for it (and one from `byAddress`'s for the session's address)
		through `RPCLimits.allow`. A call over either is refused as
		`RPCHandler.__rpc_limited` refuses it. No early return: decoders are
		inlined into dispatch.
	**/
	static function limited(body:Expr, limit:CallLimit, slots:Int, op:Expr):Expr {
		var guarded:Expr = body;
		if (limit.calls > 0 || limit.byAddress != null) {
			// Read as each call arrives, so a handler serving many sessions
			// can be given the limiter they share after it is made.
			// Typed where the metadata is, so a field of another type is
			// refused there.
			final byAddress:Expr = limit.byAddress != null ? {
				expr: ECheckType({expr: EField(macro this, limit.byAddress), pos: limit.pos}, macro :Null<crossbyte.net.RateLimiter>),
				pos: limit.pos
			} : macro null;
			final capacity:Float = limit.calls;
			final perSecond:Float = limit.calls > 0 ? limit.calls / limit.seconds : 0.0;
			guarded = macro if (crossbyte.rpc._internal.RPCLimits.allow(this.this_session, $v{limit.slot}, $v{slots}, $v{capacity}, $v{perSecond},
				$byAddress)) {
				$body;
			} else {
				this.__rpc_limited($op, requestId, crossbyte.rpc._internal.RPCWire.REFUSED_BUSY);
			};
		}
		if (limit.bytes > 0) {
			guarded = macro if (this.this_frameEnd - input.position > $v{limit.bytes}) {
				this.__rpc_limited($op, requestId, crossbyte.rpc._internal.RPCWire.REFUSED_TOO_LARGE);
			} else {
				$guarded;
			};
		}
		return guarded;
	}

	/**
		The limits of `method`, or `null` for none: the `@:rpcLimit` on the
		nearest declaration of it that has one, this class's first, or else
		the nearest class's own, which is the default for every method that
		has none. Ancestors' metadata is read, never their types (see
		`DISPATCHED_META`), and their numbers are found as their own module
		would find them.
	**/
	static function limitOf(method:MethodInfo, fields:Array<Field>, ancestors:Array<ClassType>):Null<CallLimit> {
		if (method.name == "ping") {
			return null;
		}
		final where:String = "@:rpcLimit of " + method.name;
		final own:Null<Field> = findField(fields, method.name);
		if (own != null && own.meta != null) {
			final entries = own.meta.filter(m -> m.name == LIMIT_META);
			if (entries.length > 1) {
				Context.error("A method takes one @:rpcLimit.", entries[1].pos);
			}
			if (entries.length == 1) {
				return parseLimit(entries[0], Context.getLocalModule(), where, fields, ancestors, true);
			}
		}
		for (type in ancestors) {
			for (field in type.fields.get()) {
				if (field.name == method.name) {
					final entries = field.meta.extract(LIMIT_META);
					if (entries.length > 0) {
						return parseLimit(entries[0], type.module, where, fields, ancestors, false);
					}
				}
			}
		}
		final local:ClassType = Context.getLocalClass().get();
		final classEntries = local.meta.extract(LIMIT_META);
		if (classEntries.length > 1) {
			Context.error("A handler class takes one @:rpcLimit.", classEntries[1].pos);
		}
		if (classEntries.length == 1) {
			return parseLimit(classEntries[0], Context.getLocalModule(), where + ", from " + local.name, fields, ancestors, true);
		}
		for (type in ancestors) {
			final entries = type.meta.extract(LIMIT_META);
			if (entries.length > 0) {
				return parseLimit(entries[0], type.module, where + ", from " + type.name, fields, ancestors, false);
			}
		}
		return null;
	}

	/**
		`value` with this class's own static inline constants (`MAX`, or
		`ChatHandler.MAX`) put in place, read from its build fields: being
		built, the class has no typed statics for `RPCBits.number` to find.
		Another class's are found there.
	**/
	static function ownConstants(value:Expr, fields:Array<Field>):Expr {
		final className:String = Context.getLocalClass().get().name;
		function swap(e:Expr):Expr {
			final name:Null<String> = switch (e.expr) {
				case EConst(CIdent(id)): id;
				case EField({expr: EConst(CIdent(owner))}, id) if (owner == className): id;
				case _: null;
			};
			if (name != null) {
				final field:Null<Field> = findField(fields, name);
				if (field != null && field.access != null && field.access.indexOf(AStatic) >= 0 && field.access.indexOf(AInline) >= 0) {
					switch (field.kind) {
						case FVar(_, constant) if (constant != null):
							return swap(constant);
						case _:
					}
				}
			}
			return haxe.macro.ExprTools.map(e, swap);
		}
		return swap(value);
	}

	/**
		An `@:rpcLimit`'s named values, checked: `calls` in `seconds` (1 unless
		given), `bytes`, and `byAddress`, a field of the handler holding a
		`crossbyte.net.RateLimiter`. A number is a literal or a static inline
		constant, as `@:quantize`'s bounds are, and `own` when the metadata is
		this class's, whose own constants are read from its build fields.
		Nothing given, or only zeros, is no limit, which takes a method out of
		its class's.
	**/
	static function parseLimit(entry:MetadataEntry, module:Null<String>, where:String, fields:Array<Field>, ancestors:Array<ClassType>,
			own:Bool):Null<CallLimit> {
		final number = (value:Expr, what:String) -> RPCBits.number(own ? ownConstants(value, fields) : value, where, module, value.pos, what);
		var calls:Float = 0;
		var seconds:Float = 1;
		var bytes:Float = 0;
		var byAddress:Null<String> = null;
		var timed:Bool = false;
		final seen:Array<String> = [];
		for (param in (entry.params != null ? entry.params : [])) {
			switch (param.expr) {
				case EBinop(OpAssign, {expr: EConst(CIdent(name))}, value):
					if (seen.indexOf(name) >= 0) {
						Context.error('RPC $where: $name is given twice.', param.pos);
					}
					seen.push(name);
					switch (name) {
						case "calls":
							calls = number(value, "calls");
							if (calls != Math.ffloor(calls) || calls < 0 || calls > 2147483647.0) {
								Context.error('RPC $where: calls is a whole number, 0 or more, not $calls.', value.pos);
							}
						case "seconds":
							timed = true;
							seconds = number(value, "seconds");
							if (!Math.isFinite(seconds) || !(seconds > 0)) {
								Context.error('RPC $where: seconds is more than 0, not $seconds.', value.pos);
							}
						case "bytes":
							bytes = number(value, "bytes");
							if (bytes != Math.ffloor(bytes) || bytes < 0 || bytes > 2147483647.0) {
								Context.error('RPC $where: bytes is a whole number, 0 or more, not $bytes.', value.pos);
							}
						case "byAddress":
							byAddress = switch (value.expr) {
								case EConst(CIdent(field)): field;
								case _: Context.error('RPC $where: byAddress names a field of the handler holding a RateLimiter, as byAddress = perClient.', value.pos);
							}
							if (findField(fields, byAddress) == null && ancestorField(ancestors, byAddress) == null) {
								Context.error('RPC $where: byAddress names $byAddress, and this handler has no field of that name.', value.pos);
							}
						case _:
							Context.error('RPC $where: $name is not one of its values. ' + LIMIT_USAGE, param.pos);
					}
				case _:
					Context.error('RPC $where: ' + LIMIT_USAGE, param.pos);
			}
		}
		if (timed && calls == 0) {
			Context.error('RPC $where: seconds goes with calls, the calls those seconds allow.', entry.pos);
		}
		if (calls == 0 && bytes == 0 && byAddress == null) {
			return null;
		}
		return {
			calls: Std.int(calls),
			seconds: seconds,
			bytes: Std.int(bytes),
			byAddress: byAddress,
			pos: entry.pos,
			slot: -1
		};
	}

	/**
		Fails the build for an `@:rpcLimit` on a contract's method, or one
		of the contracts it extends, which would be read by nothing: a
		contract is what both sides share, and its limits are the handler's.
		Only metadata is read.
	**/
	static function requireNoContractLimits(contract:ClassType):Void {
		for (field in contract.fields.get()) {
			if (field.meta.has(LIMIT_META)) {
				Context.error("@:rpcLimit goes on the handler's method, not the contract's: a contract is what both sides share, and a limit is the handler's.",
					field.meta.extract(LIMIT_META)[0].pos);
			}
		}
		for (parent in contract.interfaces) {
			requireNoContractLimits(parent.t.get());
		}
	}

	/** Where the class or one of `fields` carries `@:rpcLimit`, or `null`. **/
	static function limitMetaPos(fields:Array<Field>):Null<Position> {
		final local:ClassType = Context.getLocalClass().get();
		if (local.meta.has(LIMIT_META)) {
			return local.meta.extract(LIMIT_META)[0].pos;
		}
		for (field in fields) {
			if (field.meta != null) {
				for (entry in field.meta) {
					if (entry.name == LIMIT_META) {
						return entry.pos;
					}
				}
			}
		}
		return null;
	}

	// ---------------------------------------------------------- hierarchies

	/** The handler classes this one extends, nearest first, up to RPCHandler. **/
	static function handlerAncestors():Array<ClassType> {
		final ancestors = new Array<ClassType>();
		var parent = Context.getLocalClass().get().superClass;
		while (parent != null) {
			final type = parent.t.get();
			if (type.pack.join(".") == "crossbyte.rpc" && type.name == "RPCHandler") {
				break;
			}
			ancestors.push(type);
			parent = type.superClass;
		}
		return ancestors;
	}

	/** `name` as the nearest of `ancestors` to declare it has it, or `null`. **/
	static function ancestorField(ancestors:Array<ClassType>, name:String):Null<ClassField> {
		for (type in ancestors) {
			for (field in type.fields.get()) {
				if (field.name == name) {
					return field;
				}
			}
		}
		return null;
	}

	/** What the nearest ancestor's generated dispatch() answers, as it recorded it. **/
	static function inheritedMethods(ancestors:Array<ClassType>):Array<MethodInfo> {
		final methods = new Array<MethodInfo>();
		final dispatch = ancestorField(ancestors, "dispatch");
		if (dispatch == null || !dispatch.meta.has(DISPATCHED_META)) {
			return methods;
		}
		for (entry in dispatch.meta.extract(DISPATCHED_META)) {
			for (param in entry.params) {
				switch (param.expr) {
					case EFunction(FNamed(name, _), fn):
						methods.push({
							idx: -1,
							name: name,
							pos: param.pos,
							args: [
								for (arg in fn.args)
									({
										name: arg.name,
										opt: arg.opt,
										type: arg.type,
										value: null,
										meta: arg.meta != null ? arg.meta : []
									} : FunctionArg)
							],
							ret: fn.ret != null ? fn.ret : macro :Void,
							op: RPCContractMacroTools.opOfMethod(name, fn.args, answerOf(fn.ret, param.pos), param.pos)
						});
					default:
				}
			}
		}
		return methods;
	}

	/**
		A dispatched method's signature, as a handler extending this one reads
		it: a function expression, never typed, whose types are written out in
		full: they are read in the child's module, which need not import, nor
		see the typedefs of, this one's. Resolving a type path types no method.
	**/
	static function signatureOf(method:MethodInfo):Expr {
		return {
			expr: EFunction(FNamed(method.name, false), {
				args: [
					for (arg in method.args)
						({
							name: arg.name,
							opt: arg.opt,
							type: RPCContractMacroTools.fullType(arg.type, method.pos),
							value: null,
							meta: RPCContractMacroTools.isReused(arg) ? [{name: RPCContractMacroTools.REUSE_META, params: [], pos: method.pos}] : []
						} : FunctionArg)
				],
				ret: RPCContractMacroTools.fullType(method.ret, method.pos),
				expr: null
			}),
			pos: method.pos
		};
	}

	static function requireSameSignature(inherited:MethodInfo, name:String, args:Array<FunctionArg>, ret:ComplexType):Void {
		var same = inherited.args.length == args.length && sameType(inherited.ret, ret, inherited.pos);
		for (i in 0...args.length) {
			if (!same) {
				break;
			}
			same = sameType(unwrapNull(inherited.args[i].type), unwrapNull(args[i].type), inherited.pos);
		}
		if (!same) {
			Context.error("RPC handler method '" + name + "', inherited, does not match the shared contract's signature.", inherited.pos);
		}
	}

	/** Whether `body` returns a value; a function nested in it returns its own. **/
	static function returnsValue(body:Null<Expr>):Bool {
		var found = false;
		function walk(e:Expr):Void {
			if (found || e == null) {
				return;
			}
			switch (e.expr) {
				case EReturn(value) if (value != null):
					found = true;
				case EFunction(_, _):
				default:
					e.iter(walk);
			}
		}
		walk(body);
		return found;
	}

	static function findMethod(methods:Array<MethodInfo>, name:String):Null<MethodInfo> {
		for (method in methods) {
			if (method.name == name) {
				return method;
			}
		}
		return null;
	}

	static function hasMethod(methods:Array<MethodInfo>, name:String):Bool {
		for (method in methods) {
			if (method.name == name) {
				return true;
			}
		}
		return false;
	}

	/** This class's path as part of an identifier, so each class's decoders are its own. **/
	static function classTag():String {
		final type = Context.getLocalClass().get();
		return type.pack.concat([type.name]).join("_");
	}

	static function readerForArg(a:FunctionArg, pos:Position):Expr {
		var ct = a.type;
		// Through a typedef too, as the commands side decides it.
		var isOpt = a.opt || RPCContractMacroTools.isNullable(ct, pos);
		var base = unwrapNull(ct);
		var kind = RPCKinds.of(base, pos);
		if (kind == null) {
			Context.error("Unsupported RPC arg type " + RPCKinds.nameOf(base, pos) + " for '" + a.name + "'", pos);
		}
		return RPCKinds.read(kind, isOpt, macro input, macro this.this_frameEnd);
	}

	/** What an argument's local holds until it has been read. **/
	static function zeroForArg(a:FunctionArg, pos:Position):Expr {
		final kind = RPCKinds.of(unwrapNull(a.type), pos);
		if (kind == null) {
			// Refused, naming the method, where its reader is made.
			return macro null;
		}
		return RPCKinds.zero(kind, a.opt || RPCContractMacroTools.isNullable(a.type, pos));
	}

	/** Fails the build unless an answer of type `ret` can be sent. **/
	static function requireAnswerKind(ret:ComplexType, m:MethodInfo):Void {
		final base = unwrapNull(ret);
		if (RPCKinds.of(base, m.pos) == null) {
			Context.error("Unsupported RPC response return type " + RPCKinds.nameOf(base, m.pos) + " for '" + m.name + "'", m.pos);
		}
	}

	static function localTypeForArg(a:FunctionArg):ComplexType {
		return a.opt ? makeNullType(unwrapNull(a.type)) : a.type;
	}

	/**
		Frames `value` as the answer to `requestId` and sends it: on the
		session whose call is running, or on `session` for a call answered
		later.
	**/
	static function sendResponseExpr(op:Int, requestId:Expr, value:Expr, ret:ComplexType, pos:Position, ?session:Expr):Expr {
		// A `Null<T>` answer says first whether it is there, as its caller
		// reads it; written bare, the caller would read the answer's first
		// byte as the presence byte and misread the rest, and a null String
		// could not be written at all.
		final optional:Bool = RPCContractMacroTools.isNullable(ret, pos);
		final kind = RPCKinds.of(unwrapNull(ret), pos);
		// Begun with room for the most the answer can hold, as a call's frame
		// is (see RPCCommandMacro): the length, flags and op, a varint id, and
		// the value, sized first, which is where one that cannot be sent is
		// refused, as the method failing.
		final size:Int = RPCKinds.size(kind, optional);
		final room:Expr = size >= 0 ? macro $v{FRAME_HEAD + size} : macro $v{FRAME_HEAD} + $e{RPCKinds.room(kind, optional, value)};
		var writeValue:Expr = RPCKinds.write(kind, optional, macro framed, value);
		if (kind.compound) {
			// A null inside an array or a structure is found as it is written:
			// the frame goes back to the session, and the method fails as if
			// it had thrown.
			writeValue = macro try $writeValue catch (__error:Dynamic) {
				this.__rpc_dropFrame(__on, framed);
				throw __error;
			};
		}
		// On the session whose call is running, or on the one a call answered
		// later came from.
		final on:Expr = session == null ? macro this.this_session : session;
		return macro {
			var __on:crossbyte.rpc.RPCSession<Dynamic, Dynamic> = $on;
			var framed:crossbyte.rpc._internal.RPCFrame = this.__rpc_frame(__on, $room, $v{op}, $requestId);
			$writeValue;
			this.__rpc_answerOn(__on, framed.finish());
		};
	}

	static function isNullWrapped(ct:ComplexType):Bool {
		return switch (ct) {
			case TPath({name: "Null", params: _}): true;
			case _: false;
		}
	}

	static function unwrapNull(ct:ComplexType):ComplexType {
		return switch (ct) {
			case TPath({name: "Null", params: [TPType(inner)]}): inner;
			case _: ct;
		}
	}

	static function makeNullType(ct:ComplexType):ComplexType {
		return TPath({pack: [], name: "Null", params: [TPType(ct)]});
	}

	static function isVoid(ct:ComplexType):Bool {
		return switch (Context.follow(Context.resolveType(ct, Context.currentPos()))) {
			case TAbstract(typeRef, _) if (typeRef.get().name == "Void"): true;
			case _: false;
		}
	}

	static inline function pathKey(pack:Array<String>, name:String):String {
		return (pack.length > 0 ? pack.join(".") + "." : "") + name;
	}

	static function findField(fields:Array<Field>, name:String):Null<Field> {
		for (field in fields) {
			if (field.name == name) {
				return field;
			}
		}
		return null;
	}

	static function sameType(actual:ComplexType, expected:ComplexType, pos:Position):Bool {
		return normalizedTypeKey(actual, pos) == normalizedTypeKey(expected, pos);
	}

	static function normalizedTypeKey(ct:ComplexType, pos:Position):String {
		return normalizedResolvedTypeKey(Context.follow(Context.resolveType(ct, pos)));
	}

	static function normalizedResolvedTypeKey(type:Type):String {
		return switch (type) {
			case TAbstract(typeRef, params):
				final typeDef = typeRef.get();
				if (typeDef.name == "Void") {
					"Void";
				} else if (typeDef.name == "Null" && params.length == 1) {
					"Null<" + normalizedResolvedTypeKey(Context.follow(params[0])) + ">";
				} else {
					// With its parameters: `Map<String, Int>` is not `Map<String, String>`.
					pathKey(typeDef.pack, typeDef.name) + paramsKey(params);
				}
			case TInst(typeRef, params):
				pathKey(typeRef.get().pack, typeRef.get().name) + paramsKey(params);
			case TType(typeRef, params):
				pathKey(typeRef.get().pack, typeRef.get().name) + paramsKey(params);
			case _:
				Std.string(type);
		}
	}

	/** A type's parameters, compared too: `Future<Int>` is not `Future<String>`. **/
	static function paramsKey(params:Array<Type>):String {
		if (params.length == 0) {
			return "";
		}
		return "<" + [for (param in params) normalizedResolvedTypeKey(Context.follow(param))].join(",") + ">";
	}

	private static function injectPing(fields:Array<Field>):Void {
		var pos = Context.currentPos();
		fields.push({
			name: "ping",
			access: [APublic, AInline],
			kind: FFun({
				args: [],
				ret: macro :Void,
				expr: macro {
					#if debug
					crossbyte.utils.Logger.info("PACKET SENT: PING");
					#end
				}
			}),
			pos: pos
		});
	}
}

/** An argument read into what a session keeps for it: its field in the holder, its type, how one is made, and how one is poisoned. **/
private typedef ReusedArg = {
	field:String,
	type:ComplexType,
	make:Expr,
	poison:Null<Expr->Expr>,
	local:String
}

/**
	A method's `@:rpcLimit`, resolved at the build: `calls` in `seconds` (0
	calls, no rate limit), the most argument `bytes` (0, none), the field
	holding a `RateLimiter` by address, and the method's bucket among its
	handler's, -1 for none.
**/
private typedef CallLimit = {
	calls:Int,
	seconds:Float,
	bytes:Int,
	byAddress:Null<String>,
	pos:Position,
	slot:Int
}

/** An op a generated dispatch answers, and the method it calls. **/
private typedef DispatchEntry = {
	op:Int,
	method:MethodInfo
}

private typedef MethodInfo = {
	idx:Int,
	name:String,
	pos:Position,
	args:Array<FunctionArg>,
	ret:ComplexType,
	op:Int
}
#end
