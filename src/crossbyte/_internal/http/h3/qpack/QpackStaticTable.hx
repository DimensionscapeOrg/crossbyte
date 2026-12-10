package crossbyte._internal.http.h3.qpack;

import crossbyte._internal.http.h2.hpack.HpackHeader;

/**
	QPACK's static table (RFC 9204 Appendix A): 99 fields both sides know,
	numbered from 0.
**/
final class QpackStaticTable {
	public static inline var LENGTH:Int = 99;

	public static final NAMES:Array<String> = [
		":authority", ":path", "age", "content-disposition", "content-length", "cookie", "date", "etag", "if-modified-since", "if-none-match",
		"last-modified", "link", "location", "referer", "set-cookie", ":method", ":method", ":method", ":method", ":method", ":method",
		":method", ":scheme", ":scheme", ":status", ":status", ":status", ":status", ":status", "accept", "accept", "accept-encoding",
		"accept-ranges", "access-control-allow-headers", "access-control-allow-headers", "access-control-allow-origin", "cache-control",
		"cache-control", "cache-control", "cache-control", "cache-control", "cache-control", "content-encoding", "content-encoding",
		"content-type", "content-type", "content-type", "content-type", "content-type", "content-type", "content-type", "content-type",
		"content-type", "content-type", "content-type", "range", "strict-transport-security", "strict-transport-security",
		"strict-transport-security", "vary", "vary", "x-content-type-options", "x-xss-protection", ":status", ":status", ":status", ":status",
		":status", ":status", ":status", ":status", ":status", "accept-language", "access-control-allow-credentials",
		"access-control-allow-credentials", "access-control-allow-headers", "access-control-allow-methods", "access-control-allow-methods",
		"access-control-allow-methods", "access-control-expose-headers", "access-control-request-headers", "access-control-request-method",
		"access-control-request-method", "alt-svc", "authorization", "content-security-policy", "early-data", "expect-ct", "forwarded",
		"if-range", "origin", "purpose", "server", "timing-allow-origin", "upgrade-insecure-requests", "user-agent", "x-forwarded-for",
		"x-frame-options", "x-frame-options"
	];

	public static final VALUES:Array<String> = [
		"", "/", "0", "", "0", "", "", "", "", "", "", "", "", "", "", "CONNECT", "DELETE", "GET", "HEAD", "OPTIONS", "POST", "PUT", "http",
		"https", "103", "200", "304", "404", "503", "*/*", "application/dns-message", "gzip, deflate, br", "bytes", "cache-control",
		"content-type", "*", "max-age=0", "max-age=2592000", "max-age=604800", "no-cache", "no-store", "public, max-age=31536000", "br", "gzip",
		"application/dns-message", "application/javascript", "application/json", "application/x-www-form-urlencoded", "image/gif", "image/jpeg",
		"image/png", "text/css", "text/html; charset=utf-8", "text/plain", "text/plain;charset=utf-8", "bytes=0-", "max-age=31536000",
		"max-age=31536000; includesubdomains", "max-age=31536000; includesubdomains; preload", "accept-encoding", "origin", "nosniff",
		"1; mode=block", "100", "204", "206", "302", "400", "403", "421", "425", "500", "", "FALSE", "TRUE", "*", "get", "get, post, options",
		"options", "content-length", "content-type", "get", "post", "clear", "", "script-src 'none'; object-src 'none'; base-uri 'none'", "1",
		"", "", "", "", "prefetch", "", "*", "1", "", "", "deny", "sameorigin"
	];

	/** The entries as fields, made once: a static entry is the commonest field in a section. **/
	public static final FIELDS:Array<HpackHeader> = [for (i in 0...LENGTH) new HpackHeader(NAMES[i], VALUES[i])];

	// The entries of each name, in order.
	private static final __byName:Map<String, Array<Int>> = __indexNames();

	private static function __indexNames():Map<String, Array<Int>> {
		var byName:Map<String, Array<Int>> = new Map();
		for (i in 0...LENGTH) {
			var entries:Null<Array<Int>> = byName.get(NAMES[i]);
			if (entries == null) {
				entries = [];
				byName.set(NAMES[i], entries);
			}
			entries.push(i);
		}
		return byName;
	}

	/**
		Where `name: value` is in the table: its index when both match, and
		otherwise, when only the name does, `-2 - index` of an entry with that
		name. -1 when the name is not there.
	**/
	public static function find(name:String, value:String):Int {
		var entries:Null<Array<Int>> = __byName.get(name);
		if (entries == null) {
			return -1;
		}
		for (index in entries) {
			if (VALUES[index] == value) {
				return index;
			}
		}
		return -2 - entries[0];
	}

	/** The index of the `:status` field for `status`, or -1 for one the table does not list. **/
	public static function status(status:Int):Int {
		return switch (status) {
			case 103: 24;
			case 200: 25;
			case 304: 26;
			case 404: 27;
			case 503: 28;
			case 100: 63;
			case 204: 64;
			case 206: 65;
			case 302: 66;
			case 400: 67;
			case 403: 68;
			case 421: 69;
			case 425: 70;
			case 500: 71;
			case _: -1;
		}
	}
}
