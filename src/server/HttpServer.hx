package server;

import Types.UploadResponse;
import haxe.crypto.Sha256;
import haxe.extern.EitherType;
import haxe.io.Path;
import js.node.Buffer;
import js.node.Fs.Fs;
import js.node.Http;
import js.node.Https;
import js.node.Path as JsPath;
import js.node.http.ClientRequest;
import js.node.http.IncomingMessage;
import js.node.http.ServerResponse;
import js.node.url.URL;
import json2object.ErrorUtils;
import json2object.JsonParser;
import server.cache.Cache;
import sys.FileSystem;

@:structInit
private class HttpServerConfig {
	public final dir:String;
	public final customDir:String = null;
	public final allowLocalRequests = false;
	public final enableCORS = false;
	public final cache:Cache = null;
}

typedef GateRequest = {
	password:String,
}

typedef AdminRegisterRequest = {
	name:String,
	password:String,
	passwordConfirmation:String,
	token:String,
}

class HttpServer {
	static final mimeTypes = [
		"html" => "text/html",
		"js" => "text/javascript",
		"css" => "text/css",
		"json" => "application/json",
		"png" => "image/png",
		"jpg" => "image/jpeg",
		"jpeg" => "image/jpeg",
		"gif" => "image/gif",
		"webp" => "image/webp",
		"avif" => "image/avif",
		"svg" => "image/svg+xml",
		"ico" => "image/x-icon",
		"wav" => "audio/wav",
		"mp3" => "audio/mpeg",
		"ogg" => "audio/ogg",
		"mp4" => "video/mp4",
		"webm" => "video/webm",
		"mkv" => "video/x-matroska",
		"mov" => "video/quicktime",
		"m4v" => "video/mp4",
		"avi" => "video/x-msvideo",
		"vtt" => "text/vtt",
		"srt" => "text/plain",
		"ass" => "text/plain",
		"woff" => "application/font-woff",
		"ttf" => "application/font-ttf",
		"eot" => "application/vnd.ms-fontobject",
		"otf" => "application/font-otf",
		"wasm" => "application/wasm"
	];

	final main:Main;
	final dir:String;
	final customDir:String;
	final hasCustomRes = false;
	final allowedLocalFiles:Map<String, Bool> = [];
	final allowLocalRequests = false;
	final enableCORS = false;
	final cache:Cache = null;
	final CHUNK_SIZE = 1024 * 1024 * 5; // 5 MB
	// temp media data while file is uploading to allow instant streaming
	final uploadingFilesSizes:Map<String, Int> = [];
	final uploadingFilesLastChunks:Map<String, Buffer> = [];

	public function new(main:Main, config:HttpServerConfig):Void {
		this.main = main;
		dir = config.dir;
		customDir = config.customDir;
		allowLocalRequests = config.allowLocalRequests;
		enableCORS = config.enableCORS;
		cache = config.cache;

		if (customDir != null) hasCustomRes = FileSystem.exists(customDir);
	}

	public function serveFiles(req:IncomingMessage, res:ServerResponse):Void {
		final url = try {
			new URL(safeDecodeURI(req.url), "http://localhost");
		} catch (e) {
			new URL("/", "http://localhost");
		}
		var filePath = getPath(dir, url);
		final ext = Path.extension(filePath).toLowerCase();

		if (enableCORS) {
			res.setHeader("access-control-allow-origin", "*");
			res.setHeader("access-control-allow-headers", "content-type, range, content-name, x-client-uuid");
			res.setHeader("access-control-expose-headers", "accept-ranges, content-encoding, content-length, content-range");
			if (req.method == "OPTIONS") {
				res.setHeader("access-control-allow-methods", "GET, HEAD, POST, OPTIONS");
				res.statusCode = 204;
				res.end();
				return;
			}
		}

		res.setHeader("accept-ranges", "bytes");
		res.setHeader("content-type", getMimeType(ext));

		if (req.method == "POST") {
			if (cache != null) {
				switch url.pathname {
					case "/upload-last-chunk":
						uploadFileLastChunk(req, res);
					case "/upload":
						uploadFile(req, res);
				}
			}
			switch url.pathname {
				case "/gate":
					verifyGate(req, res);
				case "/admin-register":
					registerAdmin(req, res);
				case "/emote-upload":
					uploadEmote(req, res, url);
			}
			return;
		}

		if (allowLocalRequests && req.socket.remoteAddress == req.socket.localAddress
			|| allowedLocalFiles[url.pathname]) {
			if (isMediaExtension(ext)) {
				allowedLocalFiles[url.pathname] = true;
				if (serveMedia(req, res, url.pathname.urlDecode())) return;
			}
		}

		if (!isChildOf(dir, filePath)) {
			res.statusCode = 500;
			var rel = JsPath.relative(dir, filePath);
			res.end('Error getting the file: No access to $rel.');
			return;
		}

		if (url.pathname == "/gate") {
			if (!hasGatePassword() || hasValidGateCookie(req)) {
				res.redirect("/");
				return;
			}

			Fs.readFile('$dir/setup.html', (err:Dynamic, data:Buffer) -> {
				data = Buffer.from(localizeHtml(data.toString(), req.headers["accept-language"]));
				res.setHeader("content-type", getMimeType("html"));
				res.end(data);
			});
			return;
		}

		if (url.pathname == "/admin-register") {
			if (!hasAdminToken()) {
				res.redirect("/");
				return;
			}
			Fs.readFile('$dir/admin-register.html', (err:Dynamic, data:Buffer) -> {
				if (err != null) {
					readFileError(err, res, '$dir/admin-register.html');
					return;
				}
				data = Buffer.from(localizeHtml(data.toString(), req.headers["accept-language"]));
				res.setHeader("content-type", getMimeType("html"));
				res.end(data);
			});
			return;
		}

		if (url.pathname == "/proxy") {
			if (!proxyUrl(req, res)) {
				res.statusCode = 400;
				res.end('Proxy error: ${req.url}');
			}
			return;
		}

		if (hasCustomRes) {
			final path = getPath(customDir, url);
			if (Fs.existsSync(path)) filePath = path;
			final ext = Path.extension(filePath).toLowerCase();
			res.setHeader("content-type", getMimeType(ext));
		}

		if (isMediaExtension(ext)) {
			if (serveMedia(req, res, filePath)) return;
		}

		Fs.readFile(filePath, (err:Dynamic, data:Buffer) -> {
			if (err != null) {
				readFileError(err, res, filePath);
				return;
			}

			if (ext == "html") {
				if (hasGatePassword() && !hasValidGateCookie(req)) {
					res.redirect("/gate");
					return;
				}
				// replace ${textId} to localized strings
				data = cast localizeHtml(data.toString(), req.headers["accept-language"]);
			}
			res.end(data);
		});
	}

	function hasUploadAccess(req:IncomingMessage):Bool {
		final uuid:Null<String> = cast req.headers["x-client-uuid"];
		if (uuid == null || uuid.length == 0) return false;
		final client = main.clients.find(client -> client.uuid == uuid);
		return client != null && client.isAdmin;
	}

	/** Admin upload of custom emote file: `POST /emote-upload?name=:emote:&ext=png`. **/
	function uploadEmote(req:IncomingMessage, res:ServerResponse, url:URL) {
		inline function end(code:Int, info:String, ?errorId:String):Void {
			final json:UploadResponse = {info: info, errorId: errorId};
			res.status(code).json(json);
		}
		if (!hasUploadAccess(req)) {
			end(403, "Only admins may upload emotes.", "accessError");
			return;
		}
		final name = url.searchParams.get("name") ?? "";
		final ext = url.searchParams.get("ext") ?? "";
		final size = Std.parseInt(req.headers["content-length"]) ?? 0;
		if (size > CustomEmotes.MAX_FILE_SIZE) {
			end(413, "Emote file is too big.", "fileSize");
			req.destroy();
			return;
		}
		final body:Array<Buffer> = [];
		var total = 0;
		var aborted = false;
		req.on("data", (chunk:Buffer) -> {
			if (aborted) return;
			total += chunk.length;
			if (total > CustomEmotes.MAX_FILE_SIZE) {
				aborted = true;
				end(413, "Emote file is too big.", "fileSize");
				req.destroy();
				return;
			}
			body.push(chunk);
		});
		req.on("end", () -> {
			if (aborted) return;
			final err = main.customEmotes.addFile(name, ext, Buffer.concat(body));
			if (err != null) {
				end(400, err, "emoteError");
				return;
			}
			main.onEmotesChanged();
			end(200, "Emote added.");
		});
	}

	function uploadFileLastChunk(req:IncomingMessage, res:ServerResponse) {
		if (!hasUploadAccess(req)) {
			res.status(403).json({
				info: "Only admins may upload files.",
				errorId: "accessError"
			});
			return;
		}
		var fileName = try decodeURIComponent(req.headers["content-name"]) catch (e) "";
		if (fileName.trim().length == 0) fileName = null;
		final name = cache.getFreeFileName(fileName);
		final filePath = cache.getFilePath(name);
		final body:Array<Any> = [];
		req.on("data", chunk -> body.push(chunk));
		req.on("end", () -> {
			final buffer = Buffer.concat(body);
			uploadingFilesLastChunks[filePath] = buffer;
			final json:UploadResponse = {
				info: "File last chunk uploaded",
				url: cache.getFileUrl(name)
			}
			res.status(200).json(json);
		});
	}

	function uploadFile(req:IncomingMessage, res:ServerResponse) {
		if (!hasUploadAccess(req)) {
			res.status(403).json({
				info: "Only admins may upload files.",
				errorId: "accessError"
			});
			return;
		}
		var fileName = try decodeURIComponent(req.headers["content-name"]) catch (e) "";
		if (fileName.trim().length == 0) fileName = null;
		final name = cache.getFreeFileName(fileName);
		final filePath = cache.getFilePath(name);
		final size = Std.parseInt(req.headers["content-length"]) ?? return;

		inline function end(code:Int, json:UploadResponse):Void {
			res.status(code).json(json);
			uploadingFilesSizes.remove(filePath);
			uploadingFilesLastChunks.remove(filePath);
		}

		if (size < cache.storageLimit) {
			// do not remove older cache if file is out of limit anyway
			cache.removeOlderCache(size);
		}
		if (cache.getFreeSpace() < size) {
			end(413, { // Payload Too Large
				info: cache.notEnoughSpaceErrorText,
				errorId: "freeSpace",
			});
			req.destroy();
			final client = main.clients.getByName(name) ?? return;
			main.serverMessage(client, cache.notEnoughSpaceErrorText);
			return;
		}

		final stream = Fs.createWriteStream(filePath);
		req.pipe(stream);

		cache.add(name);
		uploadingFilesSizes[filePath] = size;

		stream.on("close", () -> {
			end(200, {
				info: "File write stream closed.",
			});
		});
		stream.on("error", err -> {
			trace(err);
			end(500, {
				info: "File write stream error.",
			});
			cache.remove(name);
		});
		req.on("error", err -> {
			trace("Request Error:", err);
			stream.destroy();
			end(500, {
				info: "File request error.",
			});
			cache.remove(name);
		});
	}

	function verifyGate(req:IncomingMessage, res:ServerResponse) {
		if (!hasGatePassword()) {
			return res.redirect("/");
		}

		final bodyChunks:Array<Buffer> = [];

		req.on("data", chunk -> {
			bodyChunks.push(chunk);
		});

		req.on("end", () -> {
			final body = Buffer.concat(bodyChunks).toString();
			final jsonParser = new JsonParser<GateRequest>();
			final jsonData = jsonParser.fromJson(body);
			if (jsonParser.errors.length > 0) {
				res.status(400).json({success: false});
				return;
			}
			final password = jsonData.password;
			if (password == main.config.gatePassword) {
				final token = getGateToken();
				res.setHeader("set-cookie", 'gate_auth=$token; Path=/; HttpOnly; SameSite=Strict');
				res.status(200).json({success: true});
			} else {
				res.status(401).json({success: false});
			}
		});
	}

	function hasGatePassword():Bool {
		final gp = main.config.gatePassword;
		return gp != null && gp.length > 0;
	}

	function hasValidGateCookie(req:IncomingMessage):Bool {
		final cookieHeader:String = req.headers["cookie"];
		if (cookieHeader == null) return false;
		final token = getGateToken();
		final needle = 'gate_auth=$token';
		for (cookie in cookieHeader.split(";")) {
			if (cookie.trim() == needle) return true;
		}
		return false;
	}

	function getGateToken():String {
		return Sha256.encode('gate_${main.config.gatePassword}_${main.config.salt}');
	}

	function hasAdminToken():Bool {
		final t = main.config.adminToken;
		return t != null && t.length > 0;
	}

	function registerAdmin(req:IncomingMessage, res:ServerResponse) {
		if (!hasAdminToken()) {
			res.status(403).json({success: false, error: "Admin registration is disabled"});
			return;
		}

		final bodyChunks:Array<Buffer> = [];
		req.on("data", chunk -> bodyChunks.push(chunk));
		req.on("end", () -> {
			final body = Buffer.concat(bodyChunks).toString();
			final jsonParser = new JsonParser<AdminRegisterRequest>();
			final jsonData = jsonParser.fromJson(body);
			if (jsonParser.errors.length > 0) {
				res.status(400).json({success: false, error: "Invalid request"});
				return;
			}
			final name = jsonData.name.trim();
			final password = jsonData.password;
			final passwordConfirmation = jsonData.passwordConfirmation;
			final token = jsonData.token;

			if (token != main.config.adminToken) {
				res.status(401).json({success: false, error: "Invalid admin token"});
				return;
			}
			if (main.isBadClientName(name)) {
				res.status(400).json({success: false, error: "Invalid username"});
				return;
			}
			final min = Main.MIN_PASSWORD_LENGTH;
			final max = Main.MAX_PASSWORD_LENGTH;
			if (password.length < min || password.length > max) {
				res.status(400).json({success: false, error: 'Password must be $min-$max characters'});
				return;
			}
			if (password != passwordConfirmation) {
				res.status(400).json({success: false, error: "Passwords do not match"});
				return;
			}
			main.addAdmin(name, password);
			res.status(200).json({success: true});
		});
	}

	function getPath(dir:String, url:URL):String {
		final filePath = dir.urlDecode() + decodeURIComponent(url.pathname);
		if (!FileSystem.isDirectory(filePath)) return filePath;
		return Path.addTrailingSlash(filePath) + "index.html";
	}

	function readFileError(err:Dynamic, res:ServerResponse, filePath:String):Void {
		res.setHeader("content-type", getMimeType("html"));
		if (err.code == "ENOENT") {
			res.statusCode = 404;
			var rel = JsPath.relative(dir, filePath);
			res.end('File $rel not found.');
		} else {
			res.statusCode = 500;
			res.end('Error getting the file: $err.');
		}
	}

	function serveMedia(req:IncomingMessage, res:ServerResponse, filePath:String):Bool {
		if (!Fs.existsSync(filePath)) return false;
		var videoSize:Int = cast Fs.statSync(filePath).size;
		// use future content length to start playing it before uploaded
		if (uploadingFilesSizes.exists(filePath)) {
			videoSize = uploadingFilesSizes[filePath];
		}
		final rangeHeader:String = req.headers["range"];
		if (rangeHeader == null) {
			res.statusCode = 200;
			res.setHeader("content-length", '$videoSize');
			final videoStream = Fs.createReadStream(filePath);
			videoStream.pipe(res);
			res.on("error", () -> videoStream.destroy());
			res.on("close", () -> videoStream.destroy());
			return true;
		}
		final range = parseRangeHeader(rangeHeader, videoSize);
		final start = range.start;
		final end = range.end;
		final contentLength = end - start + 1;

		res.setHeader("content-range", 'bytes $start-$end/$videoSize');
		res.setHeader("content-length", '$contentLength');
		res.statusCode = 206; // partial content

		// check for last chunk cache for instant play while uploading
		final buffer = uploadingFilesLastChunks[filePath];
		if (buffer != null && end == videoSize - 1 && contentLength < buffer.byteLength) {
			final bufferStart = (buffer.byteLength - contentLength).limitMin(0);
			res.end(buffer.slice(bufferStart));
			return true;
		}

		// stream the video chunk to the client
		final videoStream = Fs.createReadStream(
			filePath,
			{start: start, end: end}
		);
		videoStream.pipe(res);
		res.on("error", () -> videoStream.destroy());
		res.on("close", () -> videoStream.destroy());
		return true;
	}

	function parseRangeHeader(rangeHeader:String, videoSize:Int):{start:Int, end:Int} {
		final ranges = ~/[=-]/g.split(rangeHeader);
		var start = Std.parseInt(ranges[1]);
		var end = Std.parseInt(ranges[2]);
		// handle file end requests like `bytes=-500`: ["bytes","","500"]
		if (start == null) {
			final suffix = end ?? 0;
			start = (videoSize - suffix).limitMin(0);
			end = videoSize - 1;
		}
		if (Utils.isOutOfRange(start, 0, videoSize - 1)) start = 0;
		if (end == null) end = start + CHUNK_SIZE;
		if (Utils.isOutOfRange(end, start, videoSize - 1)) end = (videoSize - 1).limitMin(0);
		return {
			start: start,
			end: end
		};
	}

	function isMediaExtension(ext:String):Bool {
		return switch ext {
			case "mp4", "webm", "mkv", "mov", "m4v", "avi", "mp3", "ogg", "wav": true;
			case _: false;
		}
	}

	final matchLang = ~/^[A-z]+/;
	final matchVarString = ~/\${([A-z_]+)}/g;

	function localizeHtml(data:String, lang:String):String {
		if (!data.contains("<!-- localization-template -->")) return data;
		if (lang != null && matchLang.match(lang)) {
			lang = matchLang.matched(0);
		} else lang = "en";
		data = matchVarString.map(data, (regExp) -> {
			final key = regExp.matched(1);
			return Lang.get(lang, key);
		});
		return data;
	}

	function proxyUrl(req:IncomingMessage, res:ServerResponse):Bool {
		final url = req.url.replace("/proxy?url=", "");
		final proxy = proxyRequest(url, req, res, MAX_PROXY_REDIRECTS);
		if (proxy == null) return false;
		req.pipe(proxy);
		req.on("error", () -> proxy.destroy());
		return true;
	}

	static inline var MAX_PROXY_REDIRECTS = 5;
	/** Upstream must send response headers in this time (body may idle while client reads slowly). **/
	static inline var PROXY_HEADERS_TIMEOUT = 30000;

	function proxyError(res:ServerResponse, msg:String):Void {
		if (res.headersSent) {
			// abort, so client sees broken response and retries instead of waiting forever
			res.destroy();
			return;
		}
		res.statusCode = 502;
		res.setHeader("content-type", "text/plain");
		res.end(msg);
	}

	function proxyRequest(
		url:String,
		req:IncomingMessage,
		res:ServerResponse,
		redirectsLeft:Int,
		?baseUrl:URL
	):Null<ClientRequest> {
		final url = try {
			baseUrl == null ? new URL(safeDecodeURI(url)) : new URL(url, baseUrl);
		} catch (e) {
			return null;
		}
		if (url.protocol != "http:" && url.protocol != "https:") return null;
		if (url.host == req.headers["host"]) return null;
		// forward range for seeking in remote media
		final headers = new haxe.DynamicAccess<EitherType<String, Array<String>>>();
		final range = req.headers["range"];
		if (range != null) headers["range"] = range;
		final options = {
			host: url.hostname,
			port: Std.parseInt(url.port),
			path: url.pathname + url.search,
			method: req.method,
			headers: headers
		};

		final request = url.protocol == "https:" ? Https.request : Http.request;
		var proxy:ClientRequest = null;
		proxy = request(options, proxyRes -> {
			proxy.setTimeout(0);
			if (res.destroyed) {
				proxyRes.destroy();
				return;
			}
			final location:Null<String> = proxyRes.headers["location"];
			final isRedirect = proxyRes.statusCode >= 300 && proxyRes.statusCode < 400;
			if (isRedirect && location != null) {
				proxyRes.resume(); // discard redirect body
				final proxy2 = redirectsLeft > 0 ? proxyRequest(location, req, res, redirectsLeft - 1, url) : null;
				if (proxy2 == null) {
					proxyError(res, 'Proxy error: too many or invalid redirects for url ${url.href}');
					return;
				}
				proxy2.end();
				return;
			}
			proxyRes.headers["content-type"] = "application/octet-stream";
			// hop-by-hop headers of upstream connection
			proxyRes.headers.remove("connection");
			proxyRes.headers.remove("keep-alive");
			res.writeHead(proxyRes.statusCode, proxyRes.headers);
			proxyRes.pipe(res);
			// upstream connection broke mid-body: abort client response too
			proxyRes.on("close", () -> {
				if (!proxyRes.complete) res.destroy();
			});
		});
		proxy.setTimeout(PROXY_HEADERS_TIMEOUT, _ -> {
			proxy.destroy(new js.lib.Error("upstream timeout"));
		});
		proxy.on("error", err -> {
			proxy.destroy();
			proxyError(res, 'Proxy error: ${url.href}');
		});
		// clean up when client disconnects (seeking/abort)
		res.on("close", () -> {
			if (!proxy.destroyed) proxy.destroy();
		});

		return proxy;
	}

	function isChildOf(parent:String, child:String):Bool {
		final rel = JsPath.relative(parent, child);
		return rel.length > 0 && !rel.startsWith("..") && !JsPath.isAbsolute(rel);
	}

	function getMimeType(ext:String):String {
		return mimeTypes[ext] ?? "application/octet-stream";
	}

	final ctrlCharacters = ~/[\u0000-\u001F\u007F-\u009F\u2000-\u200D\uFEFF]/g;

	function safeDecodeURI(data:String):String {
		try {
			data = decodeURI(data);
		} catch (err) {
			data = "";
		}
		data = ctrlCharacters.replace(data, "");
		return data;
	}

	inline function decodeURI(data:String):String {
		return js.Syntax.code("decodeURI({0})", data);
	}

	inline function decodeURIComponent(data:String):String {
		return js.Syntax.code("decodeURIComponent({0})", data);
	}
}
