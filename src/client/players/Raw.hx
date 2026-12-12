package client.players;

import Types.PlayerType;
import Types.VideoData;
import Types.VideoDataRequest;
import Types.VideoItem;
import client.Main.getEl;
import haxe.Timer;
import js.Browser.document;
import js.Browser;
import client.players.PlaysVideo.PlaysVideoEngine;
import js.hlsjs.Hls;
import js.html.Element;
import js.html.InputElement;
import js.html.URL;
import js.html.VideoElement;
import js.html.audio.AudioContext;
import js.html.audio.GainNode;
import js.lib.Uint8Array;

class Raw implements IPlayer {
	final main:Main;
	final player:Player;
	final playerEl:Element = getEl("#ytapiplayer");
	final titleInput:InputElement = getEl("#mediatitle");
	final subsInput:InputElement = getEl("#subsurl");
	final matchName = ~/^(.+)\.(.+)/;
	var controlsHider:Timer;
	var playAllowed = true;
	var video:VideoElement;
	var isHlsPluginLoaded = false;
	var hls:Hls;
	var audioCtx:AudioContext;
	var gainNode:GainNode;
	/** playsvideo engine attached to `video` (it owns `video.src` while attached). **/
	var engine:Null<PlaysVideoEngine>;
	/** Item passed to the last `loadVideo` call. **/
	var loadedItem:Null<VideoItem>;
	/** Item that waits for async plugin/module loading. **/
	var pendingItem:Null<VideoItem>;
	/** Per-viewer `/compat` override for this item url. **/
	var forcedEngineUrl:Null<String>;
	/** Item urls that failed natively / with playsvideo, to avoid fallback loops. **/
	var nativeFailedUrl:Null<String>;
	var engineFailedUrl:Null<String>;
	var isEngineUnavailable = false;
	var noAudioHintUrl:Null<String>;
	/** Item urls this client asked to play through `/proxy`. **/
	final proxyAskedUrls:Array<String> = [];
	/** `currentTime` from last `timeupdate`, so `seeking` handler knows the jump distance. **/
	var lastTimeUpdate = 0.0;

	public function new(main:Main, player:Player) {
		this.main = main;
		this.player = player;
	}

	public function getPlayerType():PlayerType {
		return RawType;
	}

	public function isSupportedLink(url:String):Bool {
		return true;
	}

	public function isHlsItem(url:String, title:String):Bool {
		return url.contains("m3u8") || title.endsWith("m3u8");
	}

	public function getVideoData(data:VideoDataRequest, callback:(data:VideoData) -> Void):Void {
		final url = data.url;

		var title = titleInput.value.trim();
		if (title.length == 0) {
			final decodedUrl = try url.urlDecode() catch (e) url;
			final lastPart = decodedUrl.substr(decodedUrl.lastIndexOf("/") + 1);
			if (matchName.match(lastPart)) title = matchName.matched(1);
			else title = Lang.get("rawVideo");
		}

		final isHls = isHlsItem(url, title);
		if (isHls && !isHlsPluginLoaded) {
			loadHlsPlugin(() -> getVideoData(data, callback));
			return;
		}

		titleInput.value = "";
		final subs = subsInput.value.trim();
		subsInput.value = "";

		getVideoDurationWithFallback(url, isHls, duration -> {
			if (duration == 0) {
				callback({duration: duration});
				return;
			}
			callback({
				duration: duration,
				title: title,
				subs: subs,
			});
		});
	}

	/**
		Probes duration with native `<video>` first (fast, no module loading),
		then with temporary playsvideo engine for containers/codecs
		that browser cannot open (avi, some mkv/ts).
	**/
	function getVideoDurationWithFallback(url:String, isHls:Bool, callback:(duration:Float) -> Void):Void {
		getVideoDuration(url, isHls, duration -> {
			final isValid = duration > 0 && Math.isFinite(duration);
			if (isValid || isHls || isEngineUnavailable) {
				callback(isValid ? duration : 0);
				return;
			}
			PlaysVideo.probeDuration(getPlaysVideoUrl(main.tryLocalIp(url)), callback);
		});
	}

	function getVideoDuration(url:String, isHls:Bool, callback:(duration:Float) ->
		Void, isAnonCrossOrigin = false):Void {
		final video = document.createVideoElement();
		if (isAnonCrossOrigin) video.crossOrigin = "anonymous";
		video.className = "temp-videoplayer";
		video.src = url;
		var tempHls:Hls = null;
		inline function dispose():Void {
			if (playerEl.contains(video)) playerEl.removeChild(video);
			video.onerror = null;
			video.onloadedmetadata = null;
			tempHls?.destroy();
			video.pause();
			video.removeAttribute("src");
			video.load();
		}
		video.onerror = e -> {
			callback(0);
			dispose();
		}
		video.onloadedmetadata = () -> {
			callback(video.duration);
			dispose();
		}
		if (isHls) {
			tempHls = initHlsSource(video, url);
			tempHls.on(Hls.Events.ERROR, (errorType, e) -> {
				callback(0);
				dispose();
			});
		}
		playerEl.prepend(video);
	}

	function loadHlsPlugin(callback:() -> Void):Void {
		final url = "https://cdn.jsdelivr.net/npm/hls.js@latest";
		JsApi.addScriptToHead(url, () -> {
			isHlsPluginLoaded = true;
			callback();
		});
	}

	function initHlsSource(video:VideoElement, url:String, ?hls:Hls):Null<Hls> {
		if (!Hls.isSupported()) return null;
		hls?.detachMedia();
		hls ??= new Hls();
		hls.loadSource(url);
		hls.attachMedia(video);
		return hls;
	}

	function isEngineItem(item:VideoItem):Bool {
		if (isEngineUnavailable) return false;
		final url = item.url;
		if (engineFailedUrl == url) return false;
		if (forcedEngineUrl == url || nativeFailedUrl == url) return true;
		return PlaysVideo.isPlaysVideoItem(url, item.title);
	}

	/**
		Absolute url for playsvideo (its worker resolves relative urls against its own path).
		Cross-origin urls are fetched directly by the browser and never routed through `/proxy`,
		so remote host needs CORS (see `PlaysVideo.checkAccess`).
	**/
	function getPlaysVideoUrl(url:String):String {
		final location = Browser.location;
		final uri = try new URL(url, location.href) catch (e) return url;
		if (uri.protocol == "blob:" || uri.protocol == "data:") return uri.href;
		final isSameHost = uri.hostname == location.hostname || uri.hostname == main.host
			|| uri.hostname == main.globalIp;
		if (uri.origin == location.origin || (isSameHost && uri.port == location.port)) {
			return location.origin + uri.pathname + uri.search;
		}
		uri.hash = "";
		return uri.href;
	}

	static function getProxyUrl(url:String):String {
		final encoded:String = js.Syntax.code("encodeURI({0})", url);
		return Browser.location.origin + "/proxy?url=" + encoded;
	}

	public function loadVideo(item:VideoItem):Void {
		final url = main.tryLocalIp(item.url);
		final isHls = isHlsItem(url, item.title);
		pendingItem = item;
		if (isHls && !isHlsPluginLoaded) {
			loadHlsPlugin(() -> {
				if (pendingItem != item) return;
				loadVideo(item);
			});
			return;
		}
		final useEngine = !isHls && isEngineItem(item);
		if (useEngine && !PlaysVideo.isLoaded()) {
			PlaysVideo.load(isLoaded -> {
				if (pendingItem != item) return;
				if (!isLoaded) {
					isEngineUnavailable = true;
					main.serverMessage(Lang.get("playsVideoLoadError"));
				}
				loadVideo(item);
			});
			return;
		}
		pendingItem = null;
		hideNoAudioPopup();
		// we need to fully reset element if we had audio handling
		if (audioCtx != null) removeVideo();
		loadedItem = item;
		lastTimeUpdate = 0;
		// engine owns video.src, so it should be detached before any src change
		destroyEngine();
		if (video != null) {
			hls?.detachMedia();
			if (!useEngine) video.src = url;

			var i = video.children.length;
			while (i-- > 0) {
				final child = video.children[i];
				if (child.nodeName == "TRACK") child.remove();
			}
		} else {
			video = document.createVideoElement();
			video.id = "videoplayer";
			video.setAttribute("playsinline", "");
			if (!useEngine) video.src = url;
			video.oncanplaythrough = player.onCanBePlayed;
			video.onseeking = player.onSetTime;
			video.onplay = e -> {
				playAllowed = true;
				player.onPlay();
			}
			video.onpause = player.onPause;
			video.onratechange = player.onRateChange;
			video.onerror = onVideoError;
			video.addEventListener("timeupdate", checkNoAudio);
			video.addEventListener("timeupdate", () -> lastTimeUpdate = video.currentTime);
			if (!main.isAutoplayAllowed()) video.muted = true;
			playerEl.appendChild(video);
		}
		if (isHls) hls = initHlsSource(video, url, hls);
		else if (useEngine) initEngine(item, url);
		restartControlsHider();
		loadSubs(item);
	}

	function initEngine(item:VideoItem, url:String):Void {
		final engineUrl = getPlaysVideoUrl(url);
		PlaysVideo.checkAccess(engineUrl, isAllowed -> {
			if (loadedItem != item || engine != null) return;
			if (isAllowed) {
				startEngine(item, engineUrl);
				return;
			}
			// browser can't read file directly, only admin-approved proxy is possible
			if (item.proxyAllowed == true) {
				startEngine(item, getProxyUrl(engineUrl));
				return;
			}
			final host = try new URL(engineUrl).hostname catch (e) engineUrl;
			if (item.proxyAllowed == false) {
				if (!proxyAskedUrls.contains(item.url)) proxyAskedUrls.push(item.url);
				main.serverMessage(Lang.get("playsVideoProxyDenied").replace("$HOST", host));
			} else {
				if (!proxyAskedUrls.contains(item.url)) proxyAskedUrls.push(item.url);
				main.send({
					type: ProxyRequest,
					proxyRequest: {url: item.url}
				});
			}
			onEngineError(item, "no CORS access");
		});
	}

	function startEngine(item:VideoItem, engineUrl:String):Void {
		final engine = try PlaysVideo.create(video) catch (e) {
			trace(e);
			onEngineError(item, Std.string(e));
			return;
		}
		this.engine = engine;
		main.updateCompatBtn(false);
		engine.addEventListener("error", (e:Dynamic) -> {
			if (this.engine != engine) return;
			onEngineError(item, e.detail?.message ?? "unknown error");
		});
		try engine.loadUrl(engineUrl) catch (e) {
			trace(e);
			onEngineError(item, Std.string(e));
		}
	}

	function onEngineError(item:VideoItem, message:String):Void {
		trace('playsvideo error: $message');
		if (loadedItem != item) return;
		destroyEngine();
		engineFailedUrl = item.url;
		if (forcedEngineUrl == item.url) forcedEngineUrl = null;
		// try native playback once if it was not tried yet
		if (nativeFailedUrl != item.url) {
			Timer.delay(() -> {
				if (loadedItem == item) loadVideo(item);
			}, 0);
			return;
		}
		main.serverMessage(Lang.get("playsVideoError").replace("$ERROR", message));
	}

	/** Native playback failed: retry once with playsvideo. **/
	function onVideoError():Void {
		if (video == null || engine != null) return;
		final item = loadedItem ?? return;
		if (isHlsItem(item.url, item.title)) return;
		final error = video.error ?? return;
		final isUnsupported = error.code == js.html.MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED
			|| error.code == js.html.MediaError.MEDIA_ERR_DECODE;
		if (!isUnsupported) return;
		// ignore errors from previous src
		final url = main.tryLocalIp(item.url);
		final absUrl = try new URL(url, Browser.location.href).href catch (e) url;
		if (video.src != url && video.src != absUrl) return;
		if (nativeFailedUrl == item.url || engineFailedUrl == item.url) return;
		if (isEngineUnavailable) return;
		trace('Native playback failed (code ${error.code}), retrying with playsvideo');
		nativeFailedUrl = item.url;
		loadVideo(item);
	}

	/**
		Chromium plays MP4 with unsupported audio (AC-3, DTS) silently without errors.
		It's not possible to distinguish this from video without audio track,
		so we only show hint about `/compat` command once per item.
	**/
	function checkNoAudio():Void {
		if (video == null || engine != null) return;
		if (video.currentTime < 5 || video.paused) return;
		final item = loadedItem ?? return;
		if (noAudioHintUrl == item.url) return;
		if (item.voiceOverTrack != null && item.voiceOverTrack.length > 0) return;
		if (isHlsItem(item.url, item.title)) return;
		final el:Dynamic = video;
		final audioBytes:Null<Int> = el.webkitAudioDecodedByteCount;
		final videoBytes:Null<Int> = el.webkitVideoDecodedByteCount;
		final mozHasAudio:Null<Bool> = el.mozHasAudio;
		var hasNoAudio = false;
		if (audioBytes != null && videoBytes != null) {
			hasNoAudio = audioBytes == 0 && videoBytes > 0;
		} else if (mozHasAudio != null) {
			hasNoAudio = mozHasAudio == false;
		}
		noAudioHintUrl = item.url;
		if (!hasNoAudio) return;
		showNoAudioPopup();
	}

	function showNoAudioPopup():Void {
		hideNoAudioPopup();
		final popup = Utils.nodeFromString(
			'<div id="no-audio-popup" role="alert">
				<ion-icon name="volume-mute"></ion-icon>
				<div class="no-audio-text">
					<strong>${Lang.get("noAudioTitle").htmlEscape()}</strong>
					<span>${Lang.get("noAudioText").htmlEscape()}</span>
				</div>
				<button class="no-audio-fix">${Lang.get("noAudioFix").htmlEscape()}</button>
				<button class="no-audio-close" title="${Lang.get("dismiss").htmlEscape(true)}"><ion-icon name="close"></ion-icon></button>
			</div>'
		);
		popup.querySelector(".no-audio-fix").onclick = _ -> {
			hideNoAudioPopup();
			main.toggleCompatMode();
		}
		popup.querySelector(".no-audio-close").onclick = _ -> hideNoAudioPopup();
		playerEl.appendChild(popup);
	}

	function hideNoAudioPopup():Void {
		document.getElementById("no-audio-popup")?.remove();
	}

	/** Admin decided about `/proxy` playback (item already has updated `proxyAllowed`). **/
	public function onProxyApproval(item:VideoItem, approved:Bool):Void {
		// viewers who didn't ask can switch themselves with compat button
		if (!proxyAskedUrls.contains(item.url)) {
			if (!approved || player.getCurrentItem()?.url != item.url || engine != null) return;
			main.showInfoPopup(Lang.get("proxySoundAvailable"), 20000);
			main.flashCompatBtn();
			return;
		}
		// admins can change decision later, so keep url to react on re-approval
		if (!approved) {
			main.serverMessage(Lang.get("playsVideoProxyDenied").replace("$HOST", getHost(item.url)));
			return;
		}
		if (player.getCurrentItem()?.url != item.url) return;
		engineFailedUrl = null;
		forcedEngineUrl = item.url;
		main.serverMessage(Lang.get("playsVideoProxyApproved"));
		main.refreshPlayer();
	}

	static function getHost(url:String):String {
		return try new URL(url, Browser.location.href).hostname catch (e) url;
	}

	/** Toggles playsvideo for current item for this client only. Returns new state. **/
	public function toggleCompatMode():Bool {
		final item = player.getCurrentItem() ?? return false;
		final isEnabled = engine != null || pendingItem != null && isEngineItem(item);
		if (isEnabled) {
			// prefer native playback for this item
			forcedEngineUrl = null;
			engineFailedUrl = item.url;
		} else {
			forcedEngineUrl = item.url;
			isEngineUnavailable = false;
			if (engineFailedUrl == item.url) engineFailedUrl = null;
		}
		return !isEnabled;
	}

	function destroyEngine():Void {
		if (engine == null) return;
		final engine = this.engine;
		this.engine = null;
		try engine.destroy() catch (e) trace(e);
		main.updateCompatBtn(false);
	}

	public function isCompatActive():Bool {
		return engine != null;
	}

	/**
		Playsvideo (hls.js inside) moves `currentTime` by itself to skip
		small buffer holes or to nudge stalled playback.
		Such seeks should not be synced as user seeks.
	**/
	public function isCompatNudgeSeek():Bool {
		if (engine == null || video == null) return false;
		return Math.abs(video.currentTime - lastTimeUpdate) < 1;
	}

	/** Compat player is seeking or waits for segment fetching/transcoding. **/
	public function isCompatBuffering():Bool {
		if (engine == null || video == null) return false;
		return video.seeking || video.readyState < js.html.MediaElement.HAVE_FUTURE_DATA;
	}

	/** Replaces subtitle tracks of current video with `item.subs`. **/
	public function setSubs(item:VideoItem):Void {
		if (video == null) return;
		var i = video.children.length;
		while (i-- > 0) {
			final child = video.children[i];
			// keep embedded subtitles added by playsvideo
			if (engine != null && !child.classList.contains(RawSubs.trackClass)) continue;
			if (child.nodeName == "TRACK") child.remove();
		}
		loadSubs(item);
	}

	function loadSubs(item:VideoItem):Void {
		var subsUrl = item.subs ?? return;
		if (subsUrl.length == 0) return;
		if (subsUrl.startsWith("/")) {
			RawSubs.loadSubs(subsUrl, video);
			return;
		}
		if (!subsUrl.startsWith("http")) {
			final protocol = Browser.location.protocol;
			subsUrl = '$protocol//$subsUrl';
		}
		final subsUri = try {
			new URL(subsUrl);
		} catch (e) {
			Main.instance.serverMessage('Failed to add subs: bad url ($subsUrl)');
			return;
		}
		// make local url as relative path to skip proxy
		if (subsUri.hostname == main.host || subsUri.hostname == main.globalIp) {
			subsUrl = subsUri.pathname;
		}
		RawSubs.loadSubs(subsUrl, video);
	}

	function restartControlsHider():Void {
		video.controls = true;
		if (Utils.isTouch()) return;
		controlsHider?.stop();
		controlsHider = Timer.delay(() -> {
			if (video == null) return;
			video.controls = false;
		}, 3000);
		video.onmousemove = e -> {
			controlsHider?.stop();
			video.controls = true;
			video.onmousemove = null;
		}
	}

	public function boostVolume(volume:Float):Void {
		if (gainNode != null) {
			gainNode.gain.value = volume;
			return;
		}
		if (volume <= 1) return;
		// playsvideo feeds video with MSE from CORS fetches, so media element is not tainted
		if (engine == null && video.crossOrigin != "anonymous") {
			final item = player.getCurrentItem() ?? return;
			final isHls = isHlsItem(item.url, item.title);
			getVideoDuration(item.url, isHls, duration -> {
				if (duration == 0) {
					main.serverMessage("Cannot boost volume for this video, no CORS access.");
				} else {
					video.crossOrigin = "anonymous";
					boostVolume(volume);
				}
			}, true);
			return;
		}
		audioCtx ??= Utils.createAudioContext() ?? return;
		final sourceNode = audioCtx.createMediaElementSource(video);
		gainNode = audioCtx.createGain();
		gainNode.gain.value = volume;
		sourceNode.connect(gainNode);
		gainNode.connect(audioCtx.destination);

		// we need silence check if audio context is too picky about cors
		final analyzer = audioCtx.createAnalyser();
		final bufferSize = 256;
		analyzer.fftSize = bufferSize;
		sourceNode.connect(analyzer);
		final arrayBuffer = new Uint8Array(bufferSize);
		inline function isSilence():Bool {
			analyzer.getByteFrequencyData(arrayBuffer);
			var sum = 0;
			for (i in arrayBuffer) sum += i;
			return sum == 0;
		}
		// src refresh should be enough since video with
		// crossOrigin="anonymous" loads finely
		Timer.delay(() -> {
			if (engine != null) return;
			if (isSilence()) {
				final item = player.getCurrentItem() ?? return;
				video.src = item.url;
				final isHls = isHlsItem(item.url, item.title);
				initHlsSource(video, item.url, hls);
			}
		}, 300);
	}

	function destroyAudioContext():Void {
		if (audioCtx == null) return;
		gainNode = null;
		audioCtx.close();
		audioCtx = null;
	}

	public function removeVideo():Void {
		pendingItem = null;
		hideNoAudioPopup();
		if (video == null) return;
		destroyAudioContext();
		destroyEngine();
		loadedItem = null;
		hls?.detachMedia();
		video.pause();
		video.removeAttribute("src");
		video.load();
		playerEl.removeChild(video);
		video = null;
	}

	public function isVideoLoaded():Bool {
		return video != null;
	}

	public function play():Void {
		if (!playAllowed) return;
		final promise = video.play();
		if (promise == null) return;
		promise.catchError(error -> {
			// Do not try to play video anymore or Chromium will hide play button
			playAllowed = false;
		});
	}

	public function pause():Void {
		video.pause();
	}

	public function isPaused():Bool {
		return video.paused;
	}

	public function getTime():Float {
		return video.currentTime;
	}

	public function setTime(time:Float):Void {
		video.currentTime = time;
	}

	public function getPlaybackRate():Float {
		return video.playbackRate;
	}

	public function setPlaybackRate(rate:Float):Void {
		video.playbackRate = rate;
	}

	public function getVolume():Float {
		return video.volume;
	}

	public function setVolume(volume:Float):Void {
		video.volume = volume;
	}

	public function unmute():Void {
		video.muted = false;
	}
}
