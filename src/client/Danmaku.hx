package client;

import client.ClientSettings.ChatOverlayMode;
import client.Main.getEl;
import js.Browser.document;
import js.Browser.window;
import js.html.Element;

private typedef Lane = {
	/** Time (ms) the last comment in this lane started moving. */
	start:Float,
	/** Width (px) of the last comment in this lane. */
	width:Float,
	/** Speed (px/ms) of the last comment in this lane. */
	speed:Float,
}


class Danmaku {
	/** Time (ms) a comment takes to cross the whole player. **/
	static inline var DURATION = 8000;
	/** Gap (px) kept between two comments in the same lane. **/
	static inline var GAP = 24;
	/** Upper bound on simultaneous comments, to stay cheap in chat floods. **/
	static inline var MAX_ON_SCREEN = 60;
	/** Part of the player height used by lanes (keeps player controls readable). **/
	static inline var USED_HEIGHT = 0.85;
	/** Lane height relative to font size; keep in sync with `.danmaku-item` CSS. **/
	static inline var LINE_HEIGHT = 1.6;
	/** Time (ms) a top-left message stays on screen before fading out. **/
	static inline var LIST_DURATION = 6000;
	/** Max top-left messages shown at once; oldest are dropped first. **/
	static inline var LIST_MAX = 8;

	final playerEl:Element;
	final layer:Element;
	final list:Element;
	var lanes:Array<Lane> = [];
	var laneHeight = 0.0;
	var mode:ChatOverlayMode = Flying;

	public function new() {
		playerEl = getEl("#ytapiplayer");
		layer = document.createDivElement();
		layer.id = "danmaku-layer";
		layer.setAttribute("aria-hidden", "true");
		list = document.createDivElement();
		list.id = "chat-overlay-list";
		layer.appendChild(list);
		playerEl.appendChild(layer);
	}

	public function setMode(mode:ChatOverlayMode):Void {
		if (this.mode != mode) clear();
		this.mode = mode;
		layer.style.display = mode == Off ? "none" : "";
	}

	public function clear():Void {
		for (el in layer.querySelectorAll(".danmaku-item")) {
			(cast el : Element).remove();
		}
		list.textContent = "";
		lanes.resize(0);
	}

	public function add(name:String, html:String, isSelf:Bool):Void {
		if (document.hidden) return;
		switch mode {
			case Flying: addFlying(html, isSelf);
			case TopLeft: addToList(name, html, isSelf);
			case Off:
		}
	}

	function addToList(name:String, html:String, isSelf:Bool):Void {
		final el = document.createDivElement();
		el.className = isSelf ? "overlay-msg overlay-self" : "overlay-msg";
		final nameEl = document.createElement("strong");
		nameEl.className = "overlay-name";
		nameEl.textContent = '$name:';
		final textEl = document.createSpanElement();
		textEl.className = "overlay-text";
		textEl.innerHTML = html;
		for (video in textEl.getElementsByTagName("video")) {
			(cast video : js.html.VideoElement).muted = true;
		}
		el.appendChild(nameEl);
		el.appendChild(textEl);
		list.appendChild(el);
		while (list.childElementCount > LIST_MAX) {
			list.firstElementChild.remove();
		}
		haxe.Timer.delay(() -> {
			if (el.parentElement == null) return;
			final anim:Dynamic = (cast el).animate([{opacity: 1}, {opacity: 0}], {duration: 500});
			anim.onfinish = () -> el.remove();
			anim.oncancel = () -> el.remove();
		}, LIST_DURATION);
	}

	function addFlying(html:String, isSelf:Bool):Void {
		final width = layer.clientWidth;
		final height = layer.clientHeight;
		if (width == 0 || height == 0) return;
		if (layer.childElementCount - 1 >= MAX_ON_SCREEN) return;

		final el = document.createDivElement();
		el.className = isSelf ? "danmaku-item danmaku-self" : "danmaku-item";
		el.innerHTML = html;
		// skip media autoplay restrictions for video emotes
		for (video in el.getElementsByTagName("video")) {
			(cast video : js.html.VideoElement).muted = true;
		}
		el.style.visibility = "hidden";
		layer.appendChild(el);
		// measure after emotes have their real size, so lanes are computed right
		whenMediaReady(el, () -> launch(el, isSelf));
	}

	function whenMediaReady(el:Element, callback:() -> Void):Void {
		var pending = 0;
		var done = false;
		function finish():Void {
			if (done) return;
			done = true;
			callback();
		}
		function onOne():Void {
			pending--;
			if (pending <= 0) finish();
		}
		for (img in el.getElementsByTagName("img")) {
			final img:js.html.ImageElement = cast img;
			if (img.complete) continue;
			pending++;
			img.addEventListener("load", onOne, {once: true});
			img.addEventListener("error", onOne, {once: true});
		}
		for (video in el.getElementsByTagName("video")) {
			final video:js.html.VideoElement = cast video;
			if (video.readyState >= 1) continue;
			pending++;
			video.addEventListener("loadedmetadata", onOne, {once: true});
			video.addEventListener("error", onOne, {once: true});
		}
		if (pending == 0) finish();
		else haxe.Timer.delay(finish, 1000);
	}

	function launch(el:Element, isSelf:Bool):Void {
		final width = layer.clientWidth;
		final height = layer.clientHeight;
		if (mode != Flying || width == 0 || height == 0) {
			el.remove();
			return;
		}
		updateLanes(el, height);
		final itemWidth = el.offsetWidth;
		final speed = (width + itemWidth) / DURATION;
		final now = window.performance.now();
		final laneId = pickLane(now, width, itemWidth, speed);
		lanes[laneId] = {start: now, width: itemWidth, speed: speed};
		el.style.top = '${laneId * laneHeight}px';
		el.style.visibility = "";

		final anim:Dynamic = (cast el).animate([
			{transform: 'translateX(${width}px)'},
			{transform: "translateX(-100%)"}
		], {duration: DURATION, easing: "linear"});
		anim.onfinish = () -> el.remove();
		anim.oncancel = () -> el.remove();
	}

	function updateLanes(item:Element, height:Float):Void {
		final fontSize = Std.parseFloat(window.getComputedStyle(item).fontSize);
		final lineHeight = Math.isNaN(fontSize) ? 32.0 : fontSize * LINE_HEIGHT;
		if (lineHeight <= 0) return;
		final count = Std.int(Math.max(1, Math.floor(height * USED_HEIGHT / lineHeight)));
		laneHeight = lineHeight;
		if (lanes.length > count) lanes.resize(count);
		while (lanes.length < count) lanes.push(null);
	}

	function pickLane(now:Float, width:Float, itemWidth:Float, speed:Float):Int {
		var bestId = 0;
		var bestWait = Math.POSITIVE_INFINITY;
		for (i => lane in lanes) {
			if (lane == null) return i;
			// time until previous comment's tail is fully on screen (plus a gap)
			final tailFree = lane.start + (lane.width + GAP) / lane.speed;
			// new comment must not reach the left edge before the previous one leaves
			final catchUpFree = lane.start + DURATION - width / speed;
			final freeAt = Math.max(tailFree, catchUpFree);
			final wait = freeAt - now;
			if (wait <= 0) return i;
			if (wait < bestWait) {
				bestWait = wait;
				bestId = i;
			}
		}
		return bestId;
	}
}
