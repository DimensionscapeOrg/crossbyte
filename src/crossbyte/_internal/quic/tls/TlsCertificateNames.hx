package crossbyte._internal.quic.tls;

import haxe.io.Bytes;

/**
	Whether a certificate names the host a client connected to, decided the
	same way on every target (RFC 6125, RFC 9525).

	Only the subject alternative names count: a DNS name, or an IP address
	for a host given as an address. The subject's common name is ignored, as
	every browser and Go's crypto/x509 ignore it. A wildcard stands for the
	whole leftmost label and nothing else: `*.example.com` names
	`a.example.com`, not `example.com` or `a.b.example.com`.

	The DER is the peer's, so every length is checked against what is there;
	a certificate that cannot be walked names nothing.
**/
final class TlsCertificateNames {
	/** Whether the certificate `der` names `host`: a DNS name, or an IPv4 or IPv6 address as text. **/
	public static function matches(der:Bytes, host:String):Bool {
		if (der == null || host == null || host.length == 0) {
			return false;
		}
		var names:Null<SubjectNames> = read(der);
		if (names == null) {
			return false;
		}
		var address:Null<Bytes> = addressOf(host);
		if (address != null) {
			for (ip in names.addresses) {
				if (ip.compare(address) == 0) {
					return true;
				}
			}
			return false;
		}
		var name:String = host.toLowerCase();
		if (StringTools.endsWith(name, ".")) {
			name = name.substr(0, name.length - 1);
		}
		for (pattern in names.dns) {
			if (__dnsMatches(pattern.toLowerCase(), name)) {
				return true;
			}
		}
		return false;
	}

	/** The DNS names and addresses in the certificate's subjectAltName extension, or null when it cannot be read. **/
	public static function read(der:Bytes):Null<SubjectNames> {
		var names:SubjectNames = {dns: [], addresses: []};
		// Certificate ::= SEQUENCE { tbsCertificate, ... }
		var certificate:Null<Tlv> = __tlv(der, 0, der.length);
		if (certificate == null || certificate.tag != 0x30) {
			return null;
		}
		var tbs:Null<Tlv> = __tlv(der, certificate.start, certificate.end);
		if (tbs == null || tbs.tag != 0x30) {
			return null;
		}
		// Walk the TBSCertificate's fields to [3] extensions, if any.
		var at:Int = tbs.start;
		while (at < tbs.end) {
			var field:Null<Tlv> = __tlv(der, at, tbs.end);
			if (field == null) {
				return null;
			}
			if (field.tag == 0xa3) {
				var list:Null<Tlv> = __tlv(der, field.start, field.end);
				if (list == null || list.tag != 0x30) {
					return null;
				}
				var e:Int = list.start;
				while (e < list.end) {
					var extension:Null<Tlv> = __tlv(der, e, list.end);
					if (extension == null || extension.tag != 0x30) {
						return null;
					}
					var oid:Null<Tlv> = __tlv(der, extension.start, extension.end);
					if (oid == null) {
						return null;
					}
					// 2.5.29.17, subjectAltName.
					if (oid.tag == 0x06 && oid.end - oid.start == 3 && der.get(oid.start) == 0x55 && der.get(oid.start + 1) == 0x1d
						&& der.get(oid.start + 2) == 0x11) {
						var next:Null<Tlv> = __tlv(der, oid.end, extension.end);
						if (next != null && next.tag == 0x01) {
							// critical BOOLEAN
							next = __tlv(der, next.end, extension.end);
						}
						if (next == null || next.tag != 0x04) {
							return null;
						}
						var general:Null<Tlv> = __tlv(der, next.start, next.end);
						if (general == null || general.tag != 0x30) {
							return null;
						}
						var g:Int = general.start;
						while (g < general.end) {
							var item:Null<Tlv> = __tlv(der, g, general.end);
							if (item == null) {
								return null;
							}
							if (item.tag == 0x82) {
								names.dns.push(crossbyte._internal.Utf8.lenientOf(der, item.start, item.end - item.start));
							} else if (item.tag == 0x87) {
								names.addresses.push(der.sub(item.start, item.end - item.start));
							}
							g = item.end;
						}
					}
					e = extension.end;
				}
			}
			at = field.end;
		}
		return names;
	}

	/** `host` as the 4 or 16 bytes of an IP address, or null when it is not one. **/
	public static function addressOf(host:String):Null<Bytes> {
		var text:String = host;
		if (StringTools.startsWith(text, "[") && StringTools.endsWith(text, "]")) {
			text = text.substr(1, text.length - 2);
		}
		if (~/^\d{1,3}(\.\d{1,3}){3}$/.match(text)) {
			var out:Bytes = Bytes.alloc(4);
			var parts:Array<String> = text.split(".");
			for (i in 0...4) {
				var value:Int = Std.parseInt(parts[i]);
				if (value > 255) {
					return null;
				}
				out.set(i, value);
			}
			return out;
		}
		if (text.indexOf(":") < 0) {
			return null;
		}
		return __ipv6(text);
	}

	@:noCompletion private static function __ipv6(text:String):Null<Bytes> {
		if (!~/^[0-9A-Fa-f:.]+$/.match(text)) {
			return null;
		}
		var halves:Array<String> = text.split("::");
		if (halves.length > 2) {
			return null;
		}
		var head:Array<Int> = [];
		var tail:Array<Int> = [];
		if (!__groups(halves[0], head) || (halves.length == 2 && !__groups(halves[1], tail))) {
			return null;
		}
		var count:Int = head.length + tail.length;
		if ((halves.length == 1 && count != 8) || count > 7 && halves.length == 2) {
			return null;
		}
		var words:Array<Int> = head.copy();
		for (_ in 0...(8 - count)) {
			words.push(0);
		}
		for (w in tail) {
			words.push(w);
		}
		var out:Bytes = Bytes.alloc(16);
		for (i in 0...8) {
			out.set(i * 2, (words[i] >>> 8) & 0xff);
			out.set(i * 2 + 1, words[i] & 0xff);
		}
		return out;
	}

	@:noCompletion private static function __groups(part:String, into:Array<Int>):Bool {
		if (part.length == 0) {
			return true;
		}
		var groups:Array<String> = part.split(":");
		for (i in 0...groups.length) {
			var group:String = groups[i];
			if (i == groups.length - 1 && group.indexOf(".") >= 0) {
				// An embedded IPv4 address: two words.
				var v4:Null<Bytes> = addressOf(group);
				if (v4 == null || v4.length != 4) {
					return false;
				}
				into.push((v4.get(0) << 8) | v4.get(1));
				into.push((v4.get(2) << 8) | v4.get(3));
				continue;
			}
			if (group.length == 0 || group.length > 4) {
				return false;
			}
			into.push(Std.parseInt("0x" + group));
		}
		return true;
	}

	@:noCompletion private static function __dnsMatches(pattern:String, host:String):Bool {
		if (StringTools.endsWith(pattern, ".")) {
			pattern = pattern.substr(0, pattern.length - 1);
		}
		if (pattern.length == 0) {
			return false;
		}
		if (!StringTools.startsWith(pattern, "*.")) {
			return pattern.indexOf("*") < 0 && pattern == host;
		}
		var rest:String = pattern.substr(1);
		// The wildcard covers one whole label: at least one character, no dot,
		// and at least two labels after it.
		if (rest.indexOf("*") >= 0 || rest.split(".").length < 3) {
			return false;
		}
		var dot:Int = host.indexOf(".");
		return dot > 0 && host.substr(dot) == rest;
	}

	/** The DER element at `at`: its tag and where its contents start and end, or null when it overruns `limit`. **/
	@:noCompletion private static function __tlv(der:Bytes, at:Int, limit:Int):Null<Tlv> {
		if (limit - at < 2) {
			return null;
		}
		var tag:Int = der.get(at);
		var first:Int = der.get(at + 1);
		var p:Int = at + 2;
		var length:Int;
		if (first < 0x80) {
			length = first;
		} else {
			var count:Int = first & 0x7f;
			if (count == 0 || count > 3 || limit - p < count) {
				return null;
			}
			length = 0;
			for (i in 0...count) {
				length = (length << 8) | der.get(p + i);
			}
			p += count;
		}
		if (length > limit - p) {
			return null;
		}
		return {tag: tag, start: p, end: p + length};
	}
}

typedef SubjectNames = {
	var dns:Array<String>;
	var addresses:Array<Bytes>;
}

private typedef Tlv = {
	var tag:Int;
	var start:Int;
	var end:Int;
}
