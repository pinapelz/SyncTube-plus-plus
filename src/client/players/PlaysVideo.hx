package client.players;

import haxe.Timer;
import js.Browser.document;
import js.Syntax;
import js.html.EventTarget;
import js.html.VideoElement;
import js.lib.Promise;

/** `PlaysVideoEngine` from `/js/playsvideo/playsvideo.js` (ESM, loaded with dynamic `import()`). **/
extern class PlaysVideoEngine extends EventTarget {
	function loadUrl(url:String):Void;
	function destroy():Void;
}

typedef PlaysVideoReadyDetail = {
	?totalSegments:Int,
	?durationSec:Float,
	?subtitleTracks:Array<Dynamic>,
}

/**
	Loader and helpers for the `playsvideo` library, which remuxes/transcodes
	containers and audio codecs that browsers cannot play natively
	(MKV, AVI, MPEG-TS, AC-3/E-AC-3/DTS/FLAC audio) into MSE.
**/
class PlaysVideo {
	static final modulePath = "/js/playsvideo/playsvideo.js";

	/** Containers that browsers usually cannot play (or play without sound). **/
	public static final extensions = ["mkv", "avi", "ts"];

	static var engineClass:Null<Dynamic>;
	static var loadCallbacks:Null<Array<(isLoaded:Bool) -> Void>>;

	public static function isLoaded():Bool {
		return engineClass != null;
	}

	/** Item should be played with playsvideo based on url/title extension. **/
	public static function isPlaysVideoItem(url:String, title:String):Bool {
		// hls playlists (and their .ts segments) are handled by hls.js
		if (url.contains("m3u8") || title.endsWith("m3u8")) return false;
		if (extensions.contains(PathTools.urlExtension(url))) return true;
		final lowerTitle = title.toLowerCase();
		return extensions.exists(ext -> lowerTitle.endsWith('.$ext'));
	}

	public static function load(callback:(isLoaded:Bool) -> Void):Void {
		if (engineClass != null) {
			callback(true);
			return;
		}
		if (loadCallbacks != null) {
			loadCallbacks.push(callback);
			return;
		}
		loadCallbacks = [callback];
		inline function finish(isLoaded:Bool):Void {
			final callbacks = loadCallbacks;
			loadCallbacks = null;
			for (callback in callbacks) callback(isLoaded);
		}
		final promise:Promise<Dynamic> = Syntax.code("import({0})", modulePath);
		promise.then(module -> {
			engineClass = module.PlaysVideoEngine;
			if (engineClass == null) trace("playsvideo: PlaysVideoEngine export not found");
			finish(engineClass != null);
		}, err -> {
			trace("playsvideo: module loading failed", err);
			finish(false);
		});
	}

	static final accessCache:Map<String, Bool> = [];

	/**
		Checks that browser can read `url` with `fetch` (CORS + Range),
		which playsvideo needs since all work happens client-side.
		Same-origin, blob and data urls are always allowed.
	**/
	public static function checkAccess(url:String, callback:(isAllowed:Bool) -> Void):Void {
		final uri = try new js.html.URL(url, js.Browser.location.href) catch (e) {
			callback(false);
			return;
		}
		if (uri.protocol == "blob:" || uri.protocol == "data:"
			|| uri.origin == js.Browser.location.origin) {
			callback(true);
			return;
		}
		final cached = accessCache[uri.href];
		if (cached != null) {
			callback(cached);
			return;
		}
		final controller = new js.html.AbortController();
		final request:Promise<Dynamic> = Syntax.code("fetch({0}, {mode: 'cors', headers: {Range: 'bytes=0-0'}, signal: {1}})",
			uri.href, controller.signal);
		request.then(res -> {
			// headers are enough, do not download body if range is ignored
			controller.abort();
			final isAllowed:Bool = res.ok;
			accessCache[uri.href] = isAllowed;
			callback(isAllowed);
		}, err -> {
			// network error or CORS rejection (indistinguishable in browser)
			trace("playsvideo: no access to", uri.href, err);
			accessCache[uri.href] = false;
			callback(false);
		});
	}

	/** Call only after successful `load()`. **/
	public static function create(video:VideoElement):PlaysVideoEngine {
		return Syntax.code("new {0}({1})", engineClass, video);
	}

	/** Gets duration with a temporary engine, `0` on failure. **/
	public static function probeDuration(url:String, callback:(duration:Float) -> Void, timeoutMs = 20000):Void {
		load(isLoaded -> {
			if (!isLoaded) {
				callback(0);
				return;
			}
			final video = document.createVideoElement();
			video.muted = true;
			video.preload = "metadata";
			final engine = try create(video) catch (e) {
				trace(e);
				callback(0);
				return;
			}
			var isDone = false;
			var timer:Null<Timer> = null;
			function finish(duration:Null<Float>):Void {
				if (isDone) return;
				isDone = true;
				timer?.stop();
				video.onloadedmetadata = null;
				try engine.destroy() catch (e) trace(e);
				video.removeAttribute("src");
				video.load();
				final isValid = duration != null && !Math.isNaN(duration)
					&& Math.isFinite(duration) && duration > 0;
				callback(isValid ? duration : 0);
			}
			engine.addEventListener("ready", (e:Dynamic) -> {
				final detail:Null<PlaysVideoReadyDetail> = e.detail;
				final duration = detail?.durationSec;
				if (duration != null && Math.isFinite(duration) && duration > 0) {
					finish(duration);
				}
			});
			engine.addEventListener("error", (e:Dynamic) -> {
				trace("playsvideo: duration probe failed", e.detail?.message);
				finish(0);
			});
			// in case `ready` has no usable duration
			video.onloadedmetadata = () -> {
				if (Math.isFinite(video.duration) && video.duration > 0) finish(video.duration);
			}
			timer = Timer.delay(() -> finish(0), timeoutMs);
			try engine.loadUrl(url) catch (e) {
				trace(e);
				finish(0);
			}
		});
	}
}
