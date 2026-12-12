package client;

import Client.ClientData;
import client.ClientSettings.ChatOverlayMode;
import Types.Config;
import Types.Emote;
import Types.GetTimeEvent;
import Types.Permission;
import Types.VideoItem;
import Types.PlayerType;
import Types.VideoData;
import Types.VideoDataRequest;
import Types.WsEvent;
import haxe.Json;
import haxe.Timer;
import haxe.crypto.Sha256;
import js.Browser.document;
import js.Browser.window;
import js.Browser;
import js.html.ButtonElement;
import js.html.Element;
import js.html.Event;
import js.html.ImageElement;
import js.html.InputElement;
import js.html.KeyboardEvent;
import js.html.MouseEvent;
import js.html.TransitionEvent;
import js.html.URL;
import js.html.VideoElement;
import js.html.WebSocket;

typedef ChatFilter = {
	regex:EReg,
	replace:String,
	/** Set for emote filters. **/
	?emoteName:String
};

class Main {
	public static var instance(default, null):Main;
	static inline var SETTINGS_VERSION = 9;
	static inline var MAX_CHAT_MESSAGES = 200;

	public final settings:ClientSettings;
	public var isSyncActive = true;
	public var forceSyncNextTick = false;
	public var isVideoEnabled(default, null) = true;
	public final host:String;
	public var globalIp(default, null) = "";
	public var isPlaylistOpen(default, null) = true;
	public var playersCacheSupport(default, null):Array<PlayerType> = [];
	public var showingServerPause(default, null) = false;
	public var hasSeenSkipVote = false;
	public var chatInput:ChatInput;
	public var danmaku(default, null):Danmaku;

	var skipVoteCount = 0;
	var skipVoteRequired = 0;

	/** How much time passed since lastState.time update **/
	public var timeFromLastState(default, null) = 0.0;
	public final lastState:GetTimeEvent = {
		time: 0,
		rate: 1.0,
		paused: false,
		pausedByServer: false
	};

	var lastStateTimeStamp = 0.0;

	final clients:Array<Client> = [];
	var pageTitle = document.title;
	var config:Null<Config>;
	final filters:Array<ChatFilter> = [];
	var emoteManager:Null<EmoteManager>;
	var personal = new Client("Unknown", 0);
	var isConnected = false;
	var gotInitialConnection = false;
	var disabledReconnection = false;
	var disconnectNotification:Null<Timer>;
	var ws:WebSocket;
	final player:Player;
	var onTimeGet:Timer;
	var onBlinkTab:Null<Timer>;
	var gotFirstPageInteraction = false;
	var msgBuf = getEl("#messagebuffer");
	var isPageUnloading = false;
	var isPageVisible = true;

	static function main():Void {
		new Main();
	}

	function new() {
		instance = this;
		haxe.Log.trace = Utils.nativeTrace;
		player = new Player(this);
		host = Browser.location.hostname;
		if (host == "") host = "localhost";

		final defaults:ClientSettings = {
			version: SETTINGS_VERSION,
			uuid: null,
			name: "",
			hash: "",
			chatSize: 300,
			synchThreshold: 1,
			isSwapped: false,
			isUserListHidden: true,
			latestLinks: [],
			latestSubs: [],
			hotkeysEnabled: true,
			pageFullscreen: false,
			fullscreenAction: Utils.isTouch(),
			showHintList: true,
			chatOverlay: Flying,
			checkboxes: [],
			checkedCache: [],
		}
		Settings.init(defaults, settingsPatcher);
		settings = Settings.read();
		danmaku = new Danmaku();
		danmaku.setMode(settings.chatOverlay);
		emoteManager = new EmoteManager(this);

		initListeners();
		onTimeGet = new Timer(settings.synchThreshold * 1000);
		onTimeGet.run = requestTime;
		document.onvisibilitychange = () -> {
			if (!document.hidden && onBlinkTab != null) {
				document.title = getPageTitle();
				onBlinkTab.stop();
				onBlinkTab = null;
			}
		}
		Lang.init("langs", () -> {
			Buttons.initTextButtons(this);
			Buttons.initHotkeys(this, player);
			openWebSocket();
		});
		JsApi.init(this, player);

		document.addEventListener("click", onFirstInteraction);
		window.addEventListener("beforeunload", () -> isPageUnloading = true);
		window.addEventListener("blur", () -> {
			if (document.activeElement?.tagName == "IFRAME") return;
			isPageVisible = false;
		});
		window.addEventListener("focus", () -> isPageVisible = true);
		document.addEventListener("visibilitychange", () -> {
			isPageVisible = document.visibilityState == VISIBLE;
		});
	}

	function onFirstInteraction():Void {
		if (gotFirstPageInteraction) return;
		if (!player.isVideoLoaded()) return;
		gotFirstPageInteraction = true;
		player.unmute();
		if (!hasLeader() && !showingServerPause && !player.inUserInteraction) player.play();
		document.removeEventListener("click", onFirstInteraction);
	}

	function settingsPatcher(data:Any, version:Int):Any {
		switch (version) {
			case 1, 2, 3, 4:
			case 5:
				Settings.reset();
				data = Settings.read();
			case 6:
				final data:ClientSettings = data;
				data.pageFullscreen = false;
				data.fullscreenAction = Utils.isTouch();
			case 7, 8:
				final data:ClientSettings = data;
				data.chatOverlay = Flying;
			case SETTINGS_VERSION, _:
				throw 'skipped version $version';
		}
		return data;
	}

	/**
		GetTime sync for playsvideo player. Every seek there refetches segments
		and transcodes audio again, which stalls playback for some time,
		so small drifts are fixed with playback rate and seeks are not repeated
		while previous one is still loading.
	**/
	function syncCompatPlayer(state:GetTimeEvent):Void {
		final synchThreshold = settings.synchThreshold;
		final newTime = state.time;
		final time = player.getTime();
		var rate = state.rate;
		inline function applyRate():Void {
			if (player.getPlaybackRate() != rate) player.setPlaybackRate(rate);
		}
		if (player.getDuration() <= time + synchThreshold) {
			applyRate();
			return;
		}
		if (player.isPaused()) {
			if (!state.paused) player.play();
		} else {
			if (state.paused) player.pause();
		}
		player.setPauseIndicator(state.paused);
		if (state.paused) {
			applyRate();
			if (Math.abs(time - newTime) >= synchThreshold) player.setTime(newTime);
			return;
		}
		// previous seek or segment is still loading
		if (player.isCompatBuffering()) {
			applyRate();
			return;
		}
		// positive if we are behind
		final drift = newTime - time;
		final absDrift = Math.abs(drift);
		if (absDrift >= Math.max(synchThreshold, 4)) {
			applyRate();
			// +0.5s for buffering
			player.setTime(newTime + 0.5);
			return;
		}
		if (absDrift >= Math.min(0.5, synchThreshold / 2)) {
			final speedUp = absDrift >= 1.5 ? 0.1 : 0.05;
			rate *= drift > 0 ? 1 + speedUp : 1 - speedUp;
		}
		applyRate();
	}

	function requestTime():Void {
		if (!isSyncActive) return;
		if (player.isListEmpty()) return;
		if (!player.getCurrentItem().isPlayable()) return;
		send({type: GetTime});
	}

	function openWebSocket():Void {
		var protocol = "ws:";
		if (Browser.location.protocol == "https:") protocol = "wss:";
		final port = Browser.location.port;
		final colonPort = port.length > 0 ? ':$port' : port;
		final path = Browser.location.pathname;
		final query = settings.uuid == null ? "" : '?uuid=${settings.uuid}';
		ws = new WebSocket('$protocol//$host$colonPort$path$query');
		ws.onmessage = onMessage;
		ws.onopen = () -> {
			disconnectNotification?.stop();
			disconnectNotification = null;
			chatMessageConnected();
			gotInitialConnection = true;
			isConnected = true;
		}
		// if initial connection refused, or server/client is offline
		ws.onclose = () -> {
			isConnected = false;
			var notificationDelay = gotInitialConnection ? 5000 : 0;
			if (disabledReconnection) notificationDelay = 0;

			if (disconnectNotification == null) {
				disconnectNotification = Timer.delay(() -> {
					if (isConnected) return;
					chatMessageDisconnected();
					player.pause();
				}, notificationDelay);
			}

			if (disabledReconnection) return;
			final reconnectionDelay = gotInitialConnection ? 1000 : 2000;
			Timer.delay(openWebSocket, reconnectionDelay);
		}
	}

	function initListeners():Void {
		chatInput = new ChatInput(this);
		Buttons.init(this);

		var openBtn:js.html.Element = js.Browser.document.getElementById("openChatBtn");
		var openBtnFadeTimer:haxe.Timer = null;
		if (openBtn == null) {
			openBtn = js.Browser.document.createElement("button");
			openBtn.id = "openChatBtn";
			openBtn.innerText = "Expand";
			openBtn.setAttribute("style",
				"position: fixed; right: 0; top: 50%; transform: translateY(-50%); z-index: 10000; display: none; padding: .5rem; background: rgba(0,0,0,0.4); color: var(--foreground); border: none; border-radius: .25rem 0 0 .25rem; transition: opacity 200ms; opacity: 1;");
			js.Browser.document.body.appendChild(openBtn);
		}
		final toggleChatBtn = getEl("#togglechat");
		openBtn.onclick = e -> (cast toggleChatBtn : js.html.ButtonElement).click();

		openBtn.onmouseenter = e -> {
			openBtn.style.opacity = "1";
			if (openBtnFadeTimer != null) openBtnFadeTimer.stop();
		};
		openBtn.onmouseleave = e -> {
			if (openBtnFadeTimer != null) openBtnFadeTimer.stop();
			openBtnFadeTimer = Timer.delay(() -> openBtn.style.opacity = "0.25", 2000);
		};

		getEl("#togglechat").onclick = e -> {
			final chat = getEl("#chat");
			final bodyEl = getEl("body");
			var sizes = bodyEl.style.gridTemplateColumns;
			if (sizes == null || sizes == "") sizes = "1fr 4px 300px";
			var parts = sizes.split(" ");
			final chatIndex = if (settings.isSwapped) 0 else parts.length - 1;
			if (chat.style.display == "none") {
				chat.style.display = "";
				final prev = bodyEl.getAttribute("data-prev-grid");
				if (prev != null) {
					bodyEl.style.gridTemplateColumns = prev;
					bodyEl.removeAttribute("data-prev-grid");
				} else {
					parts[chatIndex] = '${settings.chatSize}px';
					if (parts.length > 1) parts[1] = '4px';
					bodyEl.style.gridTemplateColumns = parts.join(" ");
				}
				openBtn.style.display = "none";
				if (openBtnFadeTimer != null) openBtnFadeTimer.stop();
			} else {
				bodyEl.setAttribute("data-prev-grid", bodyEl.style.gridTemplateColumns);
				parts[chatIndex] = "0px";
				if (parts.length > 1) parts[1] = "0px";
				bodyEl.style.gridTemplateColumns = parts.join(" ");
				chat.style.display = "none";
				openBtn.style.display = "";
				openBtn.style.opacity = "1";
				if (openBtnFadeTimer != null) openBtnFadeTimer.stop();
				openBtnFadeTimer = Timer.delay(() -> openBtn.style.opacity = "0.25", 2000);
			}
		}

		final leaderBtn = getEl("#leader_btn");
		leaderBtn.onclick = toggleLeader;
		leaderBtn.oncontextmenu = (e:MouseEvent) -> {
			toggleLeaderAndPause();
			e.preventDefault();
		}

		final voteSkip = getEl("#voteskip");
		voteSkip.onclick = e -> {
			hasSeenSkipVote = true;
			voteSkip.classList.remove("flash");
			if (player.isListEmpty()) return;
			final items = player.getItems();
			final pos = player.getItemPos();
			send({
				type: SkipVideo,
				skipVideo: {
					url: items[pos].url
				}
			});
		}

		getEl("#queue_next").onclick = e -> addVideoUrl(false);
		getEl("#queue_end").onclick = e -> addVideoUrl(true);
		new InputWithHistory(getEl("#mediaurl"), settings.latestLinks, 10, value -> {
			addVideoUrl(true);
			return false;
		});
		getEl("#mediatitle").onkeydown = (e:KeyboardEvent) -> {
			if (e.keyCode == KeyCode.Return) addVideoUrl(true);
		}
		new InputWithHistory(getEl("#subsurl"), settings.latestSubs, 10, value -> {
			addVideoUrl(true);
			return false;
		});

		getEl("#ce_queue_next").onclick = e -> addIframe(false);
		getEl("#ce_queue_end").onclick = e -> addIframe(true);
		getEl("#customembed-title").onkeydown = (e:KeyboardEvent) -> {
			if (e.keyCode == KeyCode.Return) {
				addIframe(true);
				e.preventDefault();
			}
		}
		getEl("#customembed-content").onkeydown = getEl("#customembed-title").onkeydown;
	}

	public inline function isUser():Bool {
		return personal.isUser;
	}

	public inline function isLeader():Bool {
		return personal.isLeader;
	}

	public inline function isAdmin():Bool {
		return personal.isAdmin;
	}

	public inline function getName():String {
		return personal.name;
	}

	public function getEmotes():Array<Emote> {
		return config?.emotes ?? [];
	}

	public function hasPermission(permission:Permission):Bool {
		return personal.hasPermission(permission, config.permissions);
	}

	public final urlMask = ~/\${([0-9]+)-([0-9]+)}/g;

	function handleUrlMasks(links:Array<String>):Void {
		for (link in links) {
			if (!urlMask.match(link)) continue;
			final start = Std.parseInt(urlMask.matched(1));
			var end = Std.parseInt(urlMask.matched(2));
			if (Math.abs(start - end) > 100) continue;
			final step = end > start ? -1 : 1;
			final i = links.indexOf(link);
			links.remove(link);
			while (end != start + step) {
				links.insert(i, urlMask.replace(link, '$end'));
				end += step;
			}
		}
	}

	function addVideoUrl(atEnd:Bool):Void {
		final mediaUrl:InputElement = getEl("#mediaurl");
		final subsUrl:InputElement = getEl("#subsurl");
		final checkboxTemp:InputElement = getEl("#addfromurl .add-temp");
		final isTemp = isTempChecked(checkboxTemp);
		final checkboxCache:InputElement = getEl("#cache-on-server");
		final doCache = isAdmin()
			&& checkboxCache.checked
			&& checkboxCache.parentElement.style.display != "none";
		final url = mediaUrl.value;
		final subs = subsUrl.value;
		if (url.length == 0) return;
		mediaUrl.value = "";
		InputWithHistory.pushIfNotLast(settings.latestLinks, url);
		if (subs.length != 0) {
			InputWithHistory.pushIfNotLast(settings.latestSubs, subs);
		}
		Settings.write(settings);
		final url = ~/, ?(https?)/g.replace(url, "|$1");
		final links = url.split("|");
		handleUrlMasks(links);
		// if videos added as next, we need to load them in reverse order
		if (!atEnd) sortItemsForQueueNext(links);
		addVideoArray(links, atEnd, isTemp, doCache);
	}

	public function getLinkPlayerType(url:String):PlayerType {
		return player.getLinkPlayerType(url);
	}

	public function isSingleVideoUrl(url:String):Bool {
		return player.isSingleVideoUrl(url);
	}

	public function isExternalVideoUrl(url:String):Bool {
		url = url.ltrim();
		if (url.startsWith("/")) return false;
		final host = Browser.location.hostname;
		if (url.contains(host)) return false;
		return true;
	}

	public function sortItemsForQueueNext<T>(items:Array<T>):Void {
		if (items.length == 0) return;
		// except first item when list empty
		var first:Null<T> = null;
		if (player.isListEmpty()) first = items.shift();
		items.reverse();
		if (first != null) items.unshift(first);
	}

	function addVideoArray(links:Array<String>, atEnd:Bool, isTemp:Bool, doCache:Bool):Void {
		if (links.length == 0) return;
		final link = links.shift();
		addVideo(link, atEnd, isTemp, doCache, () -> {
			addVideoArray(links, atEnd, isTemp, doCache);
		});
	}

	public function addVideo(url:String, atEnd:Bool, isTemp:Bool, doCache:Bool, ?afterSend:() -> Void):Void {
		final protocol = Browser.location.protocol;
		if (url.startsWith("/")) {
			final host = Browser.location.hostname;
			final port = Browser.location.port;
			final colonPort = port.length > 0 ? ':$port' : port;
			url = '$protocol//$host$colonPort$url';
		}
		if (!url.startsWith("pt:")) {
			if (!url.startsWith("http")) url = '$protocol//$url';
		}

		function sendItem(data:VideoData):Void {
			send({
				type: AddVideo,
				addVideo: {
					item: {
						url: data.url ?? url,
						title: data.title ?? "",
						author: personal.name,
						duration: data.duration,
						isTemp: isTemp,
						doCache: doCache,
						subs: data.subs,
						voiceOverTrack: data.voiceOverTrack,
						playerType: data.playerType
					},
					atEnd: atEnd
				}
			});
			if (afterSend != null) afterSend();
		}

		final isServerResolvesMeta = doCache && isServerCacheServiceEnabled();

		// skip vk/vimeo api load if we cache anyway
		final linkPlayerType = getLinkPlayerType(url);
		if (isServerResolvesMeta && (linkPlayerType == VkType || linkPlayerType == VimeoType)) {
			sendItem({
				duration: 0,
				title: "",
				url: url,
				playerType: linkPlayerType
			});
			return;
		}

		final obj:VideoDataRequest = {
			url: url,
			atEnd: atEnd
		};
		player.getVideoData(obj, (data:VideoData) -> {
			if (data.duration == 0) {
				if (!isServerResolvesMeta) {
					serverMessage(Lang.get("addVideoError"));
					return;
				}
			} else {
				data.title ??= Lang.get("rawVideo");
			}
			sendItem(data);
		});
	}

	function isServerCacheServiceEnabled():Bool {
		return playersCacheSupport.exists(type -> type != RawType);
	}

	final activeUploads:Map<String, () -> Void> = [];

	public function registerUpload(url:String, cancel:() -> Void):Void {
		activeUploads[url] = cancel;
	}

	public function unregisterUpload(url:String):Void {
		activeUploads.remove(url);
	}

	function cancelUpload(url:String):Void {
		final cancel = activeUploads[url] ?? return;
		activeUploads.remove(url);
		cancel();
	}

	public function addUploadedVideo(url:String, title:String, duration:Float, atEnd:Bool, isTemp:Bool):Void {
		send({
			type: AddVideo,
			addVideo: {
				item: {
					url: url,
					title: title,
					author: personal.name,
					duration: duration,
					isTemp: isTemp,
					doCache: false,
					isIncomplete: true,
					playerType: RawType
				},
				atEnd: atEnd
			}
		});
	}

	function addIframe(atEnd:Bool):Void {
		final iframeCode:InputElement = getEl("#customembed-content");
		final iframe = iframeCode.value;
		if (iframe.length == 0) return;
		iframeCode.value = "";
		final mediaTitle:InputElement = getEl("#customembed-title");
		final title = mediaTitle.value;
		mediaTitle.value = "";
		final obj:VideoDataRequest = {
			url: iframe,
			atEnd: atEnd
		};
		player.getIframeData(obj, (data:VideoData) -> {
			if (data.duration == 0) {
				serverMessage(Lang.get("addVideoError"));
				return;
			}
			if (title.length > 0) data.title = title;
			data.title ??= "Custom Media";
			data.url ??= iframe;
			send({
				type: AddVideo,
				addVideo: {
					item: {
						url: data.url,
						title: data.title,
						author: personal.name,
						duration: data.duration,
						isTemp: true,
						doCache: false,
						playerType: IframeType
					},
					atEnd: atEnd
				}
			});
		});
	}

	public function removeVideoItem(url:String) {
		send({
			type: RemoveVideo,
			removeVideo: {
				url: url
			}
		});
	}

	public function toggleVideoElement():Bool {
		isVideoEnabled = !isVideoEnabled;
		if (!isVideoEnabled && player.hasVideo()) {
			player.removeVideo();
		} else if (isVideoEnabled && !player.isListEmpty()) {
			player.setVideo(player.getItemPos());
		}
		return isVideoEnabled;
	}

	public function isListEmpty():Bool {
		return player.isListEmpty();
	}

	/** Toggles playsvideo compatibility player for current raw video (this client only). **/
	public function toggleCompatMode():Void {
		if (player.getPlayerType() != RawType) {
			serverMessage(Lang.get("compatModeUnsupported"));
			return;
		}
		final rawPlayer = @:privateAccess player.rawPlayer;
		final isEnabled = rawPlayer.toggleCompatMode();
		serverMessage(Lang.get(isEnabled ? "compatModeOn" : "compatModeOff"));
		refreshPlayer();
	}

	public function refreshPlayer():Void {
		player.refresh();
	}

	public function getPlaylistLinks():Array<String> {
		final items = player.getItems();
		return [
			for (item in items) item.url
		];
	}

	public function tryLocalIp(url:String):String {
		if (host == globalIp) return url;
		try {
			final url = new URL(url);
			url.hostname = url.hostname.replace(globalIp, host);
			return '$url';
		} catch (e) {
			return url;
		}
	}

	function onMessage(e):Void {
		final data:WsEvent = Json.parse(e.data);
		if (config != null && config.isVerbose) {
			final t:String = cast data.type;
			final t = t.charAt(0).toLowerCase() + t.substr(1);
			trace('Event: ${data.type}', Reflect.field(data, t));
		}
		JsApi.fireEvents(data);
		switch (data.type) {
			case Connected:
				onConnected(data);
				onTimeGet.run();

			case Disconnected: // server-only
			case Login:
				onLogin(data.login.clients, data.login.clientName);

			case PasswordRequest:
				showGuestPasswordPanel();

			case LoginError:
				settings.name = "";
				settings.hash = "";
				Settings.write(settings);
				showGuestLoginPanel();

			case Logout:
				updateClients(data.logout.clients);
				personal = new Client(data.logout.clientName, 0);
				onUserGroupChanged();
				showGuestLoginPanel();
				settings.name = "";
				settings.hash = "";
				Settings.write(settings);

			case UpdateClients:
				updateClients(data.updateClients.clients);
				final oldGroup = personal.group.toInt();
				personal = clients.getByName(personal.name, personal);
				if (personal.group.toInt() != oldGroup) onUserGroupChanged();
				// leader can leave or change without SetLeader event
				setLeaderButton(isLeader());

			case BanClient: // server-only
			case KickClient:
				document.title = '*${Lang.get("kicked")}*';
				disabledReconnection = true;
				ws.close();
			case Message:
				addMessage(data.message.clientName, data.message.text);
				final name = data.message.clientName;
				danmaku.add(name, formatMessageText(data.message.text), name == personal.name);

			case ServerMessage:
				final id = data.serverMessage.textId;
				final text = switch (id) {
					case "usernameError":
						Lang.get(id).replace("$MAX", '${config.maxLoginLength}');
					case id if (id.startsWith("accessError")):
						final args = id.split("|");
						final err = Lang.get(args[0]);
						if (args[1] == null) {
							'$err.';
						} else {
							final permErr = Lang.get("noPermission").replace("$PERMISSION", args[1]);
							'$err: $permErr';
						}
					default:
						Lang.get(id);
				}
				serverMessage(text);

			case Progress:
				onProgressEvent(data);

			case AddVideo:
				player.addVideoItem(data.addVideo.item, data.addVideo.atEnd);
				if (player.itemsLength() == 1) player.setVideo(0);

			case VideoLoaded:
				resetSkipVoteUi();
				lastState.time = 0;
				updateLastStateTime();
				updatePauseState(false);
				player.setTime(0);
				player.play();
				// try to sync leader after with GetTime events
				if (isLeader() && !player.isVideoLoaded()) forceSyncNextTick = true;

			case RemoveVideo:
				final isCurrent = player.getCurrentItem()?.url == data.removeVideo.url;
				cancelUpload(data.removeVideo.url);
				player.removeItem(data.removeVideo.url);
				updateCompatBtn(false);
				if (isCurrent) resetSkipVoteUi();
				updateServerPauseUi();
				if (player.isListEmpty()) player.pause();

			case SkipVideo:
				resetSkipVoteUi();
				player.skipItem(data.skipVideo.url);
				updateServerPauseUi();
				if (player.isListEmpty()) player.pause();

			case SkipVideoStats:
				if (data.skipVideoStats.voted == 1 && skipVoteCount == 0) {
					serverMessage(Lang.get("skipVoteInitiated"));
				}
				skipVoteCount = data.skipVideoStats.voted;
				skipVoteRequired = data.skipVideoStats.required;

				final stat = '$skipVoteCount/$skipVoteRequired';
				getEl("#voteskip-text").textContent = skipVoteCount > 0 ? stat : "";
				getEl("#voteskip").title = '${Lang.get("voteForSkip")} ($stat) (Alt-S)';
				getEl("#voteskip").classList.toggle("flash", !hasSeenSkipVote && skipVoteCount > 0);

			case Pause:
				lastState.time = data.pause.time;
				updateLastStateTime();
				updatePauseState(true, lastState.pausedByServer);
				if (isLeader()) return;
				player.pause();
				player.setTime(data.pause.time);

			case Play:
				lastState.time = data.play.time;
				updateLastStateTime();
				updatePauseState(false);
				if (isLeader()) return;
				final synchThreshold = settings.synchThreshold;
				final newTime = data.play.time;
				final time = player.getTime();
				if (Math.abs(time - newTime) >= synchThreshold) {
					player.setTime(newTime);
				}
				player.play();

			case GetTime:
				data.getTime.paused ??= false;
				data.getTime.pausedByServer ??= false;
				data.getTime.rate ??= 1;

				lastState.time = data.getTime.time;
				lastState.rate = data.getTime.rate;
				updateLastStateTime();

				updatePauseState(data.getTime.paused, data.getTime.pausedByServer);

				final isCompatViewer = !isLeader() && player.isCompatActive();
				// compat viewers adjust rate themselves to fix small drifts
				if (!isCompatViewer && player.getPlaybackRate() != data.getTime.rate) {
					player.setPlaybackRate(data.getTime.rate);
				}

				final synchThreshold = settings.synchThreshold;
				final newTime = data.getTime.time;
				final time = player.getTime();
				if (isLeader() && !forceSyncNextTick) {
					// if video is loading on leader
					// move other clients back in time
					if (Math.abs(time - newTime) < synchThreshold) return;
					if (player.isCompatActive()) {
						// time is frozen while compat player loads segments,
						// so wait to move clients back only once after loading
						if (player.isCompatBuffering()) return;
						// same as seek event, but without seeking own player
						send({type: SetTime, setTime: {time: time}});
						return;
					}
					player.setTime(time, false);
					return;
				}
				if (player.isVideoLoaded()) forceSyncNextTick = false;
				if (isCompatViewer) {
					syncCompatPlayer(data.getTime);
					return;
				}
				if (player.getDuration() <= player.getTime() + synchThreshold) return;
				if (player.isPaused()) {
					if (!data.getTime.paused) player.play();
				} else {
					if (data.getTime.paused) player.pause();
				}
				player.setPauseIndicator(data.getTime.paused);
				if (Math.abs(time - newTime) < synchThreshold) return;
				// +0.5s for buffering
				if (!data.getTime.paused) player.setTime(newTime + 0.5);
				else player.setTime(newTime);

			case SetTime:
				lastState.time = data.setTime.time;
				updateLastStateTime();
				final synchThreshold = settings.synchThreshold;
				final newTime = data.setTime.time;
				final time = player.getTime();
				if (Math.abs(time - newTime) < synchThreshold) return;
				player.setTime(newTime);

			case SetRate:
				if (isLeader()) return;
				player.setPlaybackRate(data.setRate.rate);

			case Rewind:
				lastState.time = data.rewind.time;
				updateLastStateTime();
				player.setTime(data.rewind.time + 0.5);

			case Flashback: // server-only
			case SetLeader:
				clients.setLeader(data.setLeader.clientName);
				updateUserList();
				setLeaderButton(isLeader());
				if (isLeader()) player.onSetTime();
				if (!hasLeader()) updatePauseState(lastState.paused);

			case PlayItem:
				resetSkipVoteUi();
				player.setVideo(data.playItem.pos);

			case SetNextItem:
				player.setNextItem(data.setNextItem.pos);

			case ToggleItemType:
				player.toggleItemType(data.toggleItemType.pos);

			case EditVideo:
				final edit = data.editVideo;
				player.editItem(edit.url, edit.title, edit.subs);

			case ProxyRequest:
				final req = data.proxyRequest;
				final item = player.getItems().find(item -> item.url == req.url);
				if (item != null) {
					item.proxyRequestedBy = req.requestedBy;
					item.proxySizeBytes = req.sizeBytes;
				}
				updateCompatBtn(true);

			case ProxyUnavailable:
				final info = data.proxyUnavailable;
				showInfoPopup(Lang.get("proxyUnavailableText").replace("$TITLE", info.title), 20000);

			case ProxyApproval:
				final approval = data.proxyApproval;
				player.setItemProxyAllowed(approval.url, approval.approved);
				updateCompatBtn(false);

			case AddEmote, RemoveEmote: // server-only
			case UpdateEmotes:
				updateEmotes(data.updateEmotes.emotes);

			case ClearChat:
				clearChat();

			case ClearPlaylist:
				resetSkipVoteUi();
				player.clearItems();
				updateCompatBtn(false);
				updateServerPauseUi();
				if (player.isListEmpty()) player.pause();

			case ShufflePlaylist: // server-only
			case UpdatePlaylist:
				player.setItems(data.updatePlaylist.videoList);
				updateCompatBtn(false);

			case TogglePlaylistLock:
				setPlaylistLock(data.togglePlaylistLock.isOpen);

			case Dump:
				Utils.saveFile("dump.json", ApplicationJson, data.dump.data);

			case CrashTest:
		}
	}

	public function onProgressEvent(data:WsEvent):Void {
		final data = data.progress;
		final url = data.url ?? return;
		switch data.type {
			case Caching, Downloading, Uploading:
				player.setItemProgress(url, data.ratio);
			case Completed:
				player.completeItem(url);
			case Canceled:
				player.removeItem(url);
		}
	}

	function updateLastStateTime():Void {
		if (lastStateTimeStamp == 0) {
			lastStateTimeStamp = Timer.stamp();
		}
		timeFromLastState = Timer.stamp() - lastStateTimeStamp;
		lastStateTimeStamp = Timer.stamp();
	}

	function onConnected(data:WsEvent):Void {
		final connected = data.connected;

		settings.uuid = connected.uuid;
		Settings.write(settings);

		globalIp = connected.globalIp;
		playersCacheSupport = connected.playersCacheSupport;
		setConfig(connected.config);
		if (connected.isUnknownClient) {
			updateClients(connected.clients);
			personal = clients.getByName(connected.clientName, personal);
			showGuestLoginPanel();
		} else {
			onLogin(connected.clients, connected.clientName);
		}
		final guestName:InputElement = getEl("#guestname");
		var name = settings.name;
		if (name.length == 0) name = guestName.value;
		final hash = settings.hash;
		if (hash.length > 0) loginRequest(name, hash);
		else guestLogin(name);

		setLeaderButton(isLeader());
		setPlaylistLock(connected.isPlaylistOpen);
		clearChat();
		chatMessageConnected();
		for (message in connected.history) {
			addMessage(message.name, message.text, message.time);
		}
		player.setItems(connected.videoList, connected.itemPos);
		onUserGroupChanged();
		if (settings.showHintList) showChatHintList();
	}

	function showChatHintList():Void {
		var text = Lang.get("hintListStart");

		final addVideos = '<button id="addVideosHintButton">${Lang.get("addVideos")}</button>';
		text += "</br>" + Lang.get("hintListAddVideo").replace("$addVideos", addVideos);

		final requestLeader = '<button id="requestLeaderHintButton">${Lang.get("requestLeader")}</button>';
		text += "</br>"
			+ Lang.get("hintListRequestLeader").replace("$requestLeader", requestLeader);

		if (Utils.isTouch()) text += " " + Lang.get("hintListRequestLeaderTouch");
		else text += " " + Lang.get("hintListRequestLeaderMouse");

		if (Utils.isAndroid()) {
			final openInAppLink = '<button id="openInApp">${Lang.get("openInApp")}</button>';
			text += "</br>"
				+ Lang.get("hintListOpenInApp").replace("$openInApp", openInAppLink);
		}

		final hideThisMessage = '<button id="hideHintList">${Lang.get("hideThisMessage")}</button>';
		text += "</br>"
			+ Lang.get("hintListHide").replace("$hideThisMessage", hideThisMessage);

		serverMessage(text, false, false);

		getEl("#addVideosHintButton").onclick = e -> {
			final addBtn = getEl("#showmediaurl");
			addBtn.scrollIntoView();
			Timer.delay(() -> {
				if (!getEl("#addfromurl").classList.contains("collapse")) {
					getEl("#mediaurl").focus();
					return;
				}
				addBtn.onclick();
			}, 300);
		}
		getEl("#requestLeaderHintButton").onclick = (e:MouseEvent) -> {
			window.scrollTo(0, 0);
			if (Utils.isTouch()) blinkLeaderButton();
		}
		getEl("#requestLeaderHintButton").onpointerenter = e -> {
			if (Utils.isTouch()) return;
			getEl("#leader_btn").classList.add("hint");
		}
		getEl("#requestLeaderHintButton").onpointerleave = e -> {
			getEl("#leader_btn").classList.remove("hint");
		}
		if (Utils.isAndroid()) {
			getEl("#openInApp").onclick = e -> {
				var isRedirected = false;
				window.addEventListener("blur", e -> isRedirected = true, {once: true});
				window.setTimeout(function() {
					if (isRedirected || document.hidden) return;
					window.location.href = "https://github.com/RblSb/SyncTubeApp#readme";
				}, 500);
				window.location.href = 'synctube://${Browser.location.href}';
				return false;
			}
		}
		getEl("#hideHintList").onclick = e -> {
			getEl("#hideHintList").parentElement.remove();
			settings.showHintList = false;
			Settings.write(settings);
		}
	}

	public function blinkLeaderButton():Void {
		getEl("#leader_btn").classList.add("hint");
		Timer.delay(() -> getEl("#leader_btn").classList.remove("hint"), 500);
	}

	function onUserGroupChanged():Void {
		if (!isAdmin() && emoteManager != null && emoteManager.isOpen()) emoteManager.close();
		final button:ButtonElement = getEl("#queue_next");
		if (personal.hasPermission(ChangeOrderPerm, config.permissions)) {
			button.disabled = false;
		} else {
			button.disabled = true;
		}
		final adminMenu = getEl("#adminMenu");
		if (isAdmin()) adminMenu.style.display = "";
		else adminMenu.style.display = "none";

		document.body.classList.toggle("is-admin", isAdmin());
		// flash if there are undecided requests from before admin joined
		updateCompatBtn(true);

		final uploadBtn = getEl("#mediaurl-upload");
		uploadBtn.style.display = isAdmin() ? "" : "none";

		final checkboxCache:InputElement = getEl("#cache-on-server");
		checkboxCache.checked = isAdmin() && checkboxCache.checked;
		checkboxCache.parentElement.style.display = isAdmin() ? "" : "none";
	}

	public function guestLogin(name:String):Void {
		if (name.length == 0) return;
		send({
			type: Login,
			login: {
				clientName: name
			}
		});
		settings.name = name;
		Settings.write(settings);
	}

	public function userLogin(name:String, password:String):Void {
		if (config.salt == null) return;
		if (password.length == 0) return;
		if (name.length == 0) name = settings.name;
		final hash = Sha256.encode(password + config.salt);
		loginRequest(name, hash);
		settings.hash = hash;
		Settings.write(settings);
	}

	public function loginRequest(name:String, hash:String):Void {
		send({
			type: Login,
			login: {
				clientName: name,
				passHash: hash
			}
		});
	}

	function setConfig(config:Config):Void {
		this.config = config;
		if (Utils.isTouch()) {
			config.requestLeaderOnPause = false;
			config.unpauseWithoutLeader = false;
		}
		pageTitle = config.channelName;
		final login:InputElement = getEl("#guestname");
		login.maxLength = config.maxLoginLength;
		final form:InputElement = getEl("#chatline");
		form.maxLength = config.maxMessageLength;

		updateEmotes(config.emotes);
		getEl("#smilesbtn").classList.remove("active");
		final smilesWrap = getEl("#smiles-wrap");
		smilesWrap.style.display = "none";
	}

	public static function isVideoEmoteUrl(url:String):Bool {
		final ext = PathTools.urlExtension(url);
		return ext == "mp4" || ext == "webm";
	}

	/** Chat filter that replaces `name` word with emote `image`. **/
	public static function createEmoteFilter(name:String, image:String, isVideo:Bool):ChatFilter {
		final tag = isVideo ? 'video autoplay="" loop="" muted=""' : "img";
		final html = '<$tag class="channel-emote" src="${image.htmlEscape(true)}" title="${name.htmlEscape(true)}"/>';
		return {
			regex: new EReg("(^| )" + escapeRegExp(name.htmlEscape()) + "(?!\\S)", "g"),
			// `$` is a replacement token
			replace: "$1" + html.replace("$", "$$"),
			emoteName: name
		};
	}

	/** Rebuilds emote chat filters and emotes panel. **/
	public function updateEmotes(emotes:Array<Emote>):Void {
		config.emotes = emotes;
		filters.resize(0);
		for (filter in config.filters) {
			filters.push({
				regex: new EReg(filter.regex, filter.flags),
				replace: filter.replace
			});
		}
		for (emote in emotes) {
			filters.push(createEmoteFilter(emote.name, emote.image, isVideoEmoteUrl(emote.image)));
		}
		final smilesList = getEl("#smiles-list");
		smilesList.onclick = (e:MouseEvent) -> {
			final el:Element = cast e.target;
			if (el == smilesList) return;
			final form:InputElement = getEl("#chatline");
			form.value += ' ${el.title}';
			form.focus();
		}
		smilesList.textContent = "";
		final isListOpen = getEl("#smilesbtn").classList.contains("active");
		for (emote in emotes) {
			final tag = isVideoEmoteUrl(emote.image) ? "video" : "img";
			final el = document.createElement(tag);
			el.className = "smile-preview";
			// images are lazy loaded on first emotes panel open
			if (isListOpen) (cast el : ImageElement).src = emote.image;
			else el.dataset.src = emote.image;
			el.title = emote.name;
			smilesList.appendChild(el);
		}
		emoteManager?.onEmotesUpdate();
	}

	function onLogin(data:Array<ClientData>, clientName:String):Void {
		updateClients(data);
		final newPersonal = clients.getByName(clientName) ?? return;
		personal = newPersonal;
		onUserGroupChanged();
		hideGuestLoginPanel();
	}

	function showGuestLoginPanel():Void {
		getEl("#guestlogin").style.display = "";
		getEl("#guestpassword").style.display = "none";
		getEl("#chatbox").style.display = "none";
		getEl("#exitBtn").textContent = Lang.get("login");
	}

	function hideGuestLoginPanel():Void {
		getEl("#guestlogin").style.display = "none";
		getEl("#guestpassword").style.display = "none";
		getEl("#chatbox").style.display = "";
		getEl("#exitBtn").textContent = Lang.get("exit");
	}

	function showGuestPasswordPanel():Void {
		getEl("#guestlogin").style.display = "none";
		getEl("#chatbox").style.display = "none";
		getEl("#guestpassword").style.display = "";
		(getEl("#guestpass") : InputElement).type = "password";
		getEl("#guestpass_icon").setAttribute("name", "eye");
	}

	function updateClients(newClients:Array<ClientData>):Void {
		clients.resize(0);
		for (client in newClients) {
			clients.push(Client.fromData(client));
		}
		updateUserList();
	}

	public function send(data:WsEvent):Void {
		if (!isConnected) return;
		ws.send(Json.stringify(data));
	}

	function chatMessageConnected():Void {
		if (isLastMessageConnectionStatus()) {
			msgBuf.removeChild(getLastMessageDiv());
		}
		final div = document.createDivElement();
		div.className = "server-msg-reconnect";
		div.textContent = Lang.get("msgConnected");
		addMessageDiv(div);
		scrollChatToEnd();
	}

	function chatMessageDisconnected():Void {
		if (isLastMessageConnectionStatus()) {
			msgBuf.removeChild(getLastMessageDiv());
		}
		final div = document.createDivElement();
		div.className = "server-msg-disconnect";
		div.textContent = Lang.get("msgDisconnected");
		addMessageDiv(div);
		scrollChatToEnd();
	}

	function isLastMessageConnectionStatus():Bool {
		return getLastMessageDiv()?.className.startsWith("server-msg");
	}

	public function serverMessage(text:String, isText = true, withTimestamp = true):Element {
		final div = document.createDivElement();
		final time = Date.now().toString().split(" ")[1];
		div.className = "server-whisper";
		div.innerHTML = '<div class="head">
			<div class="server-whisper"></div>
			<span class="timestamp">${withTimestamp ? time : ""}</span>
		</div>';
		final textDiv = div.querySelector(".server-whisper");
		if (isText) textDiv.textContent = text;
		else textDiv.innerHTML = text;
		addMessageDiv(div);
		scrollChatToEnd();
		return div;
	}

	/** Open proxy approval popups by item url. **/
	final proxyApprovalCards:Map<String, Element> = [];

	function getProxyRequestedItems():Array<VideoItem> {
		return player.getItems().filter(item -> item.proxyRequestedBy != null);
	}

	/**
		Title bar compat button: everyone on raw video can switch between native
		and playsvideo player. For admins it's always visible and also holds
		`/proxy` sound requests (flashes on new ones).
	**/
	public function updateCompatBtn(isNew:Bool):Void {
		final wrap = getEl("#compat-wrap");
		final btn = getEl("#compatbtn");
		final menu = getEl("#compat-menu");
		final items = isAdmin() ? getProxyRequestedItems() : [];
		final urls = [for (item in items) item.url];
		for (url => card in proxyApprovalCards) {
			if (urls.contains(url)) continue;
			card.remove();
			proxyApprovalCards.remove(url);
		}
		// refresh open popups to show current decision
		for (item in items) {
			final card = proxyApprovalCards[item.url] ?? continue;
			final newCard = createProxyApprovalCard(item);
			card.replaceWith(newCard);
			proxyApprovalCards[item.url] = newCard;
		}
		final isRaw = player.getPlayerType() == RawType;
		final isCompat = isRaw && @:privateAccess player.rawPlayer.isCompatActive();
		final pending = items.filter(item -> item.proxyAllowed == null).length;
		wrap.style.display = isAdmin() || isRaw ? "" : "none";
		btn.classList.toggle("active", isCompat);
		btn.title = Lang.get(isCompat ? "compatSwitchToNative" : "compatSwitchToCompat");
		btn.querySelector(".badge").textContent = pending > 0 ? '$pending' : "";
		if (isNew && pending > 0) btn.classList.add("flash");

		final toggleItem:js.html.ButtonElement = cast getEl("#compat-toggle");
		toggleItem.disabled = !isRaw;
		toggleItem.querySelector("span").textContent = Lang.get(isCompat ? "compatSwitchToNative" : "compatSwitchToCompat");
		final requestsItem = getEl("#compat-requests");
		requestsItem.querySelector("span").textContent = Lang.get("proxyRequests") + ' (${items.length})';

		inline function closeMenu() menu.style.display = "none";
		btn.onclick = e -> {
			e.stopPropagation();
			btn.classList.remove("flash");
			// admins with sound requests get a menu, everyone else switches directly
			if (items.length == 0) {
				if (isRaw) toggleCompatMode();
				return;
			}
			menu.style.display = menu.style.display == "none" ? "" : "none";
		}
		toggleItem.onclick = _ -> {
			closeMenu();
			toggleCompatMode();
		}
		requestsItem.onclick = _ -> {
			closeMenu();
			toggleProxyApprovalCards();
		}
		if (!isCompatMenuInited) {
			isCompatMenuInited = true;
			document.addEventListener("click", e -> {
				if (!wrap.contains(cast e.target)) closeMenu();
			});
		}
	}

	var isCompatMenuInited = false;

	function toggleProxyApprovalCards():Void {
		if (Lambda.count(proxyApprovalCards) > 0) {
			for (card in proxyApprovalCards) card.remove();
			proxyApprovalCards.clear();
			return;
		}
		for (item in getProxyRequestedItems()) {
			final card = createProxyApprovalCard(item);
			getPopupStack().appendChild(card);
			proxyApprovalCards[item.url] = card;
		}
	}

	/** Viewer is told sound became available and compat button flashes. **/
	public function flashCompatBtn():Void {
		getEl("#compatbtn").classList.add("flash");
	}

	/** Admin popup to approve/deny playing a video through `/proxy`, with cost estimate. **/
	function createProxyApprovalCard(item:VideoItem):Element {
		final url = item.url;
		final host = try new js.html.URL(url).hostname catch (e) url;
		final size = item.proxySizeBytes ?? 0;
		final duration = item.duration;
		final viewers = clients.length.limitMin(1);
		final unknown = Lang.get("unknown");
		final sizeText = size > 0 ? formatBytes(size) : unknown;
		final mbps = size > 0 && duration > 0 ? size * 8 / duration / 1e6 : 0.0;
		final bitrateText = mbps > 0 ? '${Math.round(mbps * 10) / 10} Mbps' : unknown;
		final hourText = mbps > 0 ? formatBytes(mbps * 1e6 / 8 * 3600) : unknown;
		final totalText = size > 0 ? formatBytes(size * viewers) : unknown;
		inline function t(key:String):String return Lang.get(key).htmlEscape();
		final text = Lang.get("proxyApprovalText")
			.replace("$NAME", item.proxyRequestedBy ?? "?")
			.replace("$TITLE", item.title)
			.replace("$HOST", host)
			.htmlEscape();
		final status = switch item.proxyAllowed {
			case true: "approved";
			case false: "denied";
			case _: "pending";
		}
		final statusText = Lang.get("proxyStatus_" + status).htmlEscape();
		final card = Utils.nodeFromString(
			'<div class="popup-card proxy-approval proxy-$status" role="alertdialog">
				<button class="popup-close" title="${t("dismiss")}"><ion-icon name="close"></ion-icon></button>
				<strong>${t("proxyApprovalTitle")}</strong>
				<p>$text</p>
				<ul>
					<li>${t("proxyCostSize")}: <b>${sizeText.htmlEscape()}</b></li>
					<li>${t("proxyCostBitrate")}: <b>${bitrateText.htmlEscape()}</b>, ${Lang.get("proxyCostPerHour").replace("$SIZE", hourText).htmlEscape()}</li>
					<li>${Lang.get("proxyCostTraffic").replace("$VIEWERS", '$viewers').replace("$TOTAL", totalText).htmlEscape()}</li>
				</ul>
				<p class="proxy-status">${t("proxyStatus")}: <b>$statusText</b></p>
				<div class="proxy-approval-buttons">
					<button class="proxy-approve">${t("approve")}</button>
					<button class="proxy-deny">${t("deny")}</button>
				</div>
			</div>'
		);
		final approveBtn:js.html.ButtonElement = cast card.querySelector(".proxy-approve");
		final denyBtn:js.html.ButtonElement = cast card.querySelector(".proxy-deny");
		approveBtn.disabled = item.proxyAllowed == true;
		denyBtn.disabled = item.proxyAllowed == false;
		inline function decide(approved:Bool):Void {
			approveBtn.disabled = true;
			denyBtn.disabled = true;
			send({
				type: ProxyApproval,
				proxyApproval: {url: url, approved: approved}
			});
		}
		approveBtn.onclick = _ -> decide(true);
		denyBtn.onclick = _ -> decide(false);
		card.querySelector(".popup-close").onclick = _ -> {
			card.remove();
			proxyApprovalCards.remove(url);
		}
		return card;
	}

	static function formatBytes(bytes:Float):String {
		final units = ["B", "KB", "MB", "GB", "TB"];
		var i = 0;
		while (bytes >= 1024 && i < units.length - 1) {
			bytes /= 1024;
			i++;
		}
		final value = i == 0 ? '${Math.round(bytes)}' : '${Math.round(bytes * 10) / 10}';
		return '$value ${units[i]}';
	}

	/** Corner stack for popups that should not get lost in chat. **/
	function getPopupStack():Element {
		var stack = document.getElementById("popup-stack");
		if (stack != null) return stack;
		stack = document.createDivElement();
		stack.id = "popup-stack";
		document.body.appendChild(stack);
		return stack;
	}

	public function showInfoPopup(text:String, ?timeoutMs:Int):Void {
		final card = Utils.nodeFromString(
			'<div class="popup-card" role="alert">
				<button class="popup-close" title="${Lang.get("dismiss").htmlEscape(true)}"><ion-icon name="close"></ion-icon></button>
				<p>${text.htmlEscape()}</p>
			</div>'
		);
		card.querySelector(".popup-close").onclick = _ -> card.remove();
		getPopupStack().appendChild(card);
		if (timeoutMs != null) Timer.delay(() -> card.remove(), timeoutMs);
	}


	public function serverHtmlMessage(el:Element):Void {
		final div = document.createDivElement();
		final time = Date.now().toString().split(" ")[1];
		div.className = "server-whisper";
		div.innerHTML = '<div class="head">
			<div class="server-whisper"></div>
			<span class="timestamp">$time</span>
		</div>';
		div.querySelector(".server-whisper").appendChild(el);
		addMessageDiv(div);
		scrollChatToEnd();
	}

	function updateUserList():Void {
		final userCount = getEl("#usercount");
		userCount.textContent = clients.length + " " + Lang.get("online");
		document.title = getPageTitle();

		final list = new StringBuf();
		for (client in clients) {
			list.add('<div class="userlist_item">');
			final iconName = lastState.paused ? "pause" : "play";
			if (client.isLeader) list.add('<ion-icon name="$iconName"></ion-icon>');
			var klass = client.isBanned ? "userlist_banned" : "";
			if (client.isAdmin) klass += " userlist_owner";
			list.add('<span class="$klass">${client.name.htmlEscape()}</span></div>');
		}
		final userlist = getEl("#userlist");
		userlist.innerHTML = list.toString();
		if (player != null) player.updateTitle();
	}

	function getPageTitle():String {
		return '$pageTitle (${clients.length})';
	}

	function clearChat():Void {
		msgBuf.textContent = "";
	}

	function getLocalDateFromUtc(utcDate:String):String {
		final date = Date.fromString(utcDate);
		final localTime = date.getTime() - date.getTimezoneOffset() * 60 * 1000;
		return Date.fromTime(localTime).toString();
	}

	/**
		Escapes message text and applies chat filters (emotes included).
		`extraFilter` is draft emote preview: it is applied last (so link filters
		do not touch its html) and replaces saved emote with the same name.
	**/
	public function formatMessageText(text:String, ?extraFilter:ChatFilter):String {
		text = text.htmlEscape();
		final skipName = extraFilter?.emoteName;
		for (filter in filters) {
			if (skipName != null && filter.emoteName == skipName) continue;
			text = filter.regex.replace(text, filter.replace);
		}
		if (extraFilter != null) text = extraFilter.regex.replace(text, extraFilter.replace);
		return text;
	}

	public function addMessage(
		name:String, text:String, ?date:String, ?extraFilter:ChatFilter
	):Element {
		final userDiv = document.createDivElement();
		userDiv.className = 'chat-msg-$name';

		final headDiv = document.createDivElement();
		headDiv.className = "head";

		final tstamp = document.createSpanElement();
		tstamp.className = "timestamp";
		if (date == null) date = Date.now().toString();
		else date = getLocalDateFromUtc(date);
		final time = date.split(" ")[1];
		tstamp.textContent = time ?? date;
		tstamp.title = date;

		final nameDiv = document.createElement("strong");
		nameDiv.className = "username";
		nameDiv.textContent = name;

		final textDiv = document.createDivElement();
		textDiv.className = "text";
		textDiv.innerHTML = formatMessageText(text, extraFilter);
		final inChatEnd = isInChatEnd();

		if (inChatEnd) { // scroll chat to end after images loaded
			for (img in textDiv.getElementsByTagName("img")) {
				img.onload = onChatImageLoaded;
			}
			for (video in textDiv.getElementsByTagName("video")) {
				video.onloadedmetadata = onChatVideoLoaded;
			}
		}

		userDiv.appendChild(headDiv);
		headDiv.appendChild(nameDiv);
		headDiv.appendChild(tstamp);
		userDiv.appendChild(textDiv);
		addMessageDiv(userDiv);

		if (inChatEnd) {
			while (msgBuf.children.length > MAX_CHAT_MESSAGES) {
				msgBuf.removeChild(getFirstMessageDiv());
			}
		}
		if (inChatEnd || name == personal.name) {
			scrollChatToEnd();
		} else {
			showScrollToChatEndBtn();
		}
		if (onBlinkTab == null) blinkTabWithTitle('*${Lang.get("chat")}*');
		if (name != personal.name) Buttons.onNewChatMessage();
		return userDiv;
	}

	function getFirstMessageDiv():Null<Element> {
		return isMessageBufferReversed() ? msgBuf.lastElementChild : msgBuf.firstElementChild;
	}

	function getLastMessageDiv():Null<Element> {
		return isMessageBufferReversed() ? msgBuf.firstElementChild : msgBuf.lastElementChild;
	}

	function addMessageDiv(userDiv:Element):Void {
		if (isMessageBufferReversed()) msgBuf.prepend(userDiv);
		else msgBuf.appendChild(userDiv);
	}

	public function showScrollToChatEndBtn():Void {
		final btn = getEl("#scroll-to-chat-end");
		btn.style.display = "";
		Timer.delay(() -> btn.style.opacity = "1", 0);
	}

	public function hideScrollToChatEndBtn():Void {
		final btn = getEl("#scroll-to-chat-end");
		if (btn.style.opacity == "0") return;
		btn.style.opacity = "0";
		btn.addEventListener("transitionend", e -> {
			btn.style.display = "none";
		}, {once: true});
	}

	public function resetSkipVoteUi():Void {
		hasSeenSkipVote = false;
		skipVoteCount = 0;
		skipVoteRequired = 0;
		getEl("#voteskip-text").textContent = "";
		getEl("#voteskip").classList.remove("flash");
	}

	public function updatePauseState(paused:Bool, pausedByServer = false):Void {
		final isPauseChanged = lastState.paused != paused;
		lastState.paused = paused;
		lastState.pausedByServer = pausedByServer;

		player.setPauseIndicator(lastState.paused);
		if (isPauseChanged) updateUserList();

		updateServerPauseUi();
	}

	public function updateServerPauseUi():Void {
		final show = lastState.pausedByServer && !player.isListEmpty();
		if (showingServerPause == show) return;
		showingServerPause = show;
		renderDynamicChin();
	}

	public function renderDynamicChin():Void {
		final chin = getEl("#dynamic-chin");
		if (!showingServerPause) {
			hideDynamicChinAnim();
			return;
		}
		chin.innerHTML = "";

		final wrapper = document.createDivElement();
		wrapper.style.display = "flex";
		wrapper.style.flexDirection = "column";
		wrapper.style.gap = "0.5rem";

		final div = document.createDivElement();
		div.className = "server-whisper";
		div.style.textAlign = "center";
		div.textContent = Lang.get("leaderDisconnectedServerOnPause");
		wrapper.appendChild(div);

		final btn = document.createButtonElement();
		btn.id = "unpause-server";
		btn.textContent = Lang.get("unpause");
		wrapper.appendChild(btn);
		btn.onclick = () -> {
			updatePauseState(lastState.paused, false);
			send({
				type: SetLeader,
				setLeader: {
					clientName: personal.name
				}
			});
			JsApi.once(SetLeader, event -> removeLeader());
		}
		chin.appendChild(wrapper);

		showDynamicChinAnim();
	}

	function showDynamicChinAnim():Void {
		final chin = getEl("#dynamic-chin");
		if (chin.style.display == "") return;
		chin.style.display = "";
		chin.style.transition = "none";
		chin.classList.remove("collapsed");
		final h = chin.clientHeight;
		chin.classList.add("collapsed");
		Timer.delay(() -> {
			chin.style.transition = "";
			chin.classList.remove("collapsed");
			chin.style.height = '${h}px';
		}, 0);
		function onTransitionEnd(e:TransitionEvent):Void {
			if (e.propertyName != "height") return;
			chin.style.height = "";
			chin.removeEventListener("transitionend", onTransitionEnd);
		}
		chin.addEventListener("transitionend", onTransitionEnd);
	}

	function hideDynamicChinAnim():Void {
		final chin = getEl("#dynamic-chin");
		if (chin.style.display == "none") return;
		final h = chin.clientHeight;
		chin.style.height = '${h}px';
		Timer.delay(() -> {
			chin.style.height = "";
			chin.classList.add("collapsed");
		}, 0);
		function onTransitionEnd(e:TransitionEvent):Void {
			if (e.propertyName != "height") return;
			chin.style.display = "none";
			chin.removeEventListener("transitionend", onTransitionEnd);
		}
		chin.addEventListener("transitionend", onTransitionEnd);
	}

	function onChatImageLoaded(e:Event):Void {
		scrollChatToEnd();
		(cast e.target : Element).onload = null;
		final btn = getEl("#scroll-to-chat-end");
		btn.style.opacity = "0";
		btn.style.display = "none";
	}

	function onChatVideoLoaded(e:Event):Void {
		final el:VideoElement = cast e.target;
		// emote box size is fixed in css, so only keep chat scrolled
		scrollChatToEnd();
		el.onloadedmetadata = null;
	}

	public function isMessageBufferReversed():Bool {
		return msgBuf.style.flexDirection == "column-reverse";
	}

	public function isInChatEnd(ignoreOffset = 50):Bool {
		final isReverse = isMessageBufferReversed();
		var scrollTop = msgBuf.scrollTop;
		// zero to negative in column-reverse
		if (isReverse) scrollTop = -scrollTop;
		if (isReverse) return scrollTop <= ignoreOffset;
		return scrollTop + msgBuf.clientHeight >= msgBuf.scrollHeight - ignoreOffset;
	}

	public function scrollChatToEnd():Void {
		final isReverse = isMessageBufferReversed();
		if (isReverse) {
			if (Utils.isMacSafari) msgBuf.scrollTop = -1;
			msgBuf.scrollTop = 0;
		} else {
			msgBuf.scrollTop = msgBuf.scrollHeight;
		}
	}

	/* Returns `true` if text should not be sent to chat */
	public function handleCommands(command:String):Bool {
		if (!command.startsWith("/")) return false;
		final parsed = Commands.parse(command);
		final args = parsed.args;
		switch (parsed.cmd?.name) {
			case null:
				final cmdNameWithoutSlash = parsed.rawCmd.substr(1);
				if (matchSimpleDate.match(cmdNameWithoutSlash)) {
					send({
						type: Rewind,
						rewind: {
							time: parseSimpleDate(cmdNameWithoutSlash)
						}
					});
				}
				return false;

			case Help:
				showChatHintList();
				return true;

			case Ban:
				mergeRedundantArgs(args, 0, 2);
				final name = args[0];
				final time = parseSimpleDate(args[1]);
				if (time < 0) return true;
				send({
					type: BanClient,
					banClient: {
						name: name,
						time: time
					}
				});
				return true;

			case Unban:
				mergeRedundantArgs(args, 0, 1);
				final name = args[0];
				send({
					type: BanClient,
					banClient: {
						name: name,
						time: 0
					}
				});
				return true;

			case Kick:
				mergeRedundantArgs(args, 0, 1);
				final name = args[0];
				send({
					type: KickClient,
					kickClient: {
						name: name
					}
				});
				return true;

			case Clear:
				send({type: ClearChat});
				return true;
			case Giveup:
				mergeRedundantArgs(args, 0, 1);
				final name = args[0] ?? "";
				send({
					type: SetLeader,
					setLeader: {
						clientName: name
					}
				});
				return true;


			case Flashback:
				send({type: Flashback});
				return false;

			case Ad:
				player.skipAd();
				return false;

			case Volume:
				var v = Std.parseFloat(args[0]);
				if (Math.isNaN(v)) v = 1;
				v = v.clamp(0, 3);
				final wasNotFull = player.getVolume() < 1;
				player.setVolume(v.clamp(0, 1));

				if (player.getPlayerType() != RawType) return true;
				if (wasNotFull && v > 1) {
					serverMessage("Volume was not maxed yet to be boosted, you can send command again.");
					return true;
				}
				final rawPlayer = @:privateAccess player.rawPlayer;
				rawPlayer.boostVolume(v);
				return true;

			case Compat:
				toggleCompatMode();
				return true;

			case Dump:
				send({type: Dump});
				return true;

			case Crash:
				send({type: CrashTest});
				return true;
		}
	}

	final matchSimpleDate = ~/^-?([0-9]+d)?([0-9]+h)?([0-9]+m)?([0-9]+s?)?$/;

	function parseSimpleDate(text:Null<String>):Int {
		if (text == null) return 0;
		if (!matchSimpleDate.match(text)) return 0;
		final matches:Array<String> = [];
		final length = Utils.matchedNum(matchSimpleDate);
		for (i in 1...length) {
			final group = matchSimpleDate.matched(i);
			if (group == null) continue;
			matches.push(group);
		}
		var seconds = 0;
		for (block in matches) {
			seconds += parseSimpleDateBlock(block);
		}
		if (text.startsWith("-")) seconds = -seconds;
		return seconds;
	}

	function parseSimpleDateBlock(block:String):Int {
		inline function time():Int {
			return Std.parseInt(block.substr(0, block.length - 1));
		}
		if (block.endsWith("s")) return time();
		else if (block.endsWith("m")) return time() * 60;
		else if (block.endsWith("h")) return time() * 60 * 60;
		else if (block.endsWith("d")) return time() * 60 * 60 * 24;
		return Std.parseInt(block);
	}

	function mergeRedundantArgs(args:Array<String>, pos:Int, newLength:Int):Void {
		final count = args.length - (newLength - 1);
		if (count < 2) return;
		args.insert(pos, args.splice(pos, count).join(" "));
	}

	public function blinkTabWithTitle(title:String):Void {
		if (!document.hidden) return;
		if (onBlinkTab != null) onBlinkTab.stop();
		onBlinkTab = new Timer(1000);
		onBlinkTab.run = () -> {
			if (document.title.startsWith(pageTitle)) {
				document.title = title;
			} else {
				document.title = getPageTitle();
			}
		}
		onBlinkTab.run();
	}

	function setLeaderButton(flag:Bool):Void {
		final leaderBtn = getEl("#leader_btn");
		leaderBtn.classList.toggle("success-bg", flag);
		// only leader can clear playlist (checked on server too)
		getEl("#clearplaylist").style.display = flag ? "" : "none";
	}

	function setPlaylistLock(isOpen:Bool):Void {
		isPlaylistOpen = isOpen;
		final lockPlaylist = getEl("#lockplaylist");
		final icon = lockPlaylist.firstElementChild;
		if (isOpen) {
			lockPlaylist.title = Lang.get("playlistOpen");
			lockPlaylist.classList.add("success");
			lockPlaylist.classList.remove("danger");
			icon.setAttribute("name", "lock-open");
		} else {
			lockPlaylist.title = Lang.get("playlistLocked");
			lockPlaylist.classList.add("danger");
			lockPlaylist.classList.remove("success");
			icon.setAttribute("name", "lock-closed");
		}
	}

	public function setSynchThreshold(s:Int):Void {
		onTimeGet.stop();
		onTimeGet = new Timer(s * 1000);
		onTimeGet.run = requestTime;
		settings.synchThreshold = s;
		Settings.write(settings);
	}

	public function toggleLeader():Void {
		// change button style before answer
		setLeaderButton(!personal.isLeader);
		final name = personal.isLeader ? "" : personal.name;
		send({
			type: SetLeader,
			setLeader: {
				clientName: name
			}
		});
	}

	public function removeLeader():Void {
		send({
			type: SetLeader,
			setLeader: {
				clientName: ""
			}
		});
	}

	public function toggleLeaderAndPause():Void {
		if (!isLeader()) {
			JsApi.once(SetLeader, event -> {
				final name = event.setLeader.clientName;
				if (name == getName()) player.pause();
			});
		}
		toggleLeader();
	}

	public function hasLeader():Bool {
		return clients.hasLeader();
	}

	public function getLeader():Null<Client> {
		return clients.getLeader();
	}

	public static function isTempChecked(checkbox:Null<InputElement>):Bool {
		if (checkbox == null) return true;
		final isHidden = checkbox.style.display == "none";
		return isHidden ? true : checkbox.checked;
	}

	public function hasLeaderOnPauseRequest():Bool {
		final hasAccess = isPageVisible && !isPageUnloading;
		return config.requestLeaderOnPause && hasAccess;
	}

	public function hasUnpauseWithoutLeader():Bool {
		final hasAccess = isPageVisible && !isPageUnloading;
		return config.unpauseWithoutLeader && hasAccess;
	}

	public function getTemplateUrl():String {
		return config.templateUrl;
	}

	public function getYoutubeApiKey():String {
		return config.youtubeApiKey;
	}

	public function getYoutubePlaylistLimit():Int {
		return config.youtubePlaylistLimit;
	}

	public function isAutoplayAllowed():Bool {
		final navigator:{
			getAutoplayPolicy:(type:String) -> Bool
		} = cast Browser.navigator;
		if (navigator.getAutoplayPolicy != null) return
			navigator.getAutoplayPolicy("mediaelement");
		return gotFirstPageInteraction;
	}

	public function isVerbose():Bool {
		return config.isVerbose;
	}

	static function escapeRegExp(regex:String):String {
		return ~/([.*+?^${}()|[\]\\])/g.replace(regex, "\\$1");
	}

	@:generic
	public static inline function getEl<T:Element>(id:String):Null<T> {
		return cast document.querySelector(id);
	}
}
