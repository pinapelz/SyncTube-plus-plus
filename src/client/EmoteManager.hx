package client;

import Types.Emote;
import Types.UploadResponse;
import client.Main.getEl;
import haxe.Json;
import js.Browser.document;
import js.Browser.window;
import js.html.Element;
import js.html.File;
import js.html.FormElement;
import js.html.ImageElement;
import js.html.InputElement;
import js.html.URL;
import js.html.VideoElement;
import js.html.XMLHttpRequest;

/**
	Admin panel to add, preview, test and remove custom emotes.
	Emotes are stored on server (`user/emotes.json`, files in `user/res/emotes/`).
**/
class EmoteManager {
	static inline var MAX_NAME_LENGTH = 32;
	static inline var MAX_FILE_SIZE = 8 * 1024 * 1024;
	/** Bigger still images are allowed, they are downscaled before upload. **/
	static inline var MAX_RESIZABLE_FILE_SIZE = 50 * 1024 * 1024;
	/** Uploaded still images are downscaled to fit this square (Discord sticker size). **/
	static inline var STANDARD_SIZE = 320;
	static final fileExtensions = ["png", "jpg", "jpeg", "gif", "webp", "avif", "mp4", "webm"];
	static final badNameChars = ~/[\s<>"'`&$\\]/;

	final main:Main;
	final panel:Element;
	final form:FormElement;
	final nameInput:InputElement;
	final urlInput:InputElement;
	final fileInput:InputElement;
	final textInput:InputElement;
	final preview:Element;
	final status:Element;
	final list:Element;
	final saveBtn:js.html.ButtonElement;
	final resizeInput:InputElement;

	var file:Null<File>;
	var fileUrl:Null<String>;
	/** Selected file is png/jpg without animation, so it can be resized. **/
	var isFileStatic = false;
	/** Natural size of draft emote, when loaded. **/
	var mediaSize:Null<{w:Int, h:Int}>;
	var isInfoStatus = false;
	/** Emote name sent to server, form resets when it appears in emote list. **/
	var pendingName:Null<String>;

	public function new(main:Main) {
		this.main = main;
		panel = getEl("#emote-manager");
		form = cast getEl("#em-form");
		nameInput = getEl("#em-name");
		urlInput = getEl("#em-url");
		fileInput = getEl("#em-file");
		textInput = getEl("#em-text");
		preview = getEl("#em-preview");
		status = getEl("#em-status");
		list = getEl("#em-list");
		saveBtn = cast getEl("#em-save");
		resizeInput = getEl("#em-resize");
		resizeInput.onchange = _ -> showMediaInfo();

		getEl("#emoteManagerBtn").onclick = _ -> {
			// close settings panel, so emote manager and chat are visible
			final showOptions = getEl("#showoptions");
			if (showOptions.classList.contains("active")) showOptions.click();
			toggle();
		}
		getEl("#em-close").onclick = _ -> close();
		nameInput.oninput = _ -> updatePreview();
		textInput.oninput = _ -> updatePreview();
		urlInput.oninput = _ -> {
			clearFile();
			updatePreview();
		}
		getEl("#em-file-btn").onclick = _ -> fileInput.click();
		fileInput.onchange = _ -> {
			final f = fileInput.files[0] ?? return;
			setFile(f);
		}
		panel.ondragover = e -> e.preventDefault();
		panel.ondrop = e -> {
			if (e.dataTransfer == null || e.dataTransfer.files.length == 0) return;
			final f = e.dataTransfer.files[0];
			e.preventDefault();
			setFile(f);
		}
		getEl("#em-test").onclick = _ -> testInChat();
		form.onsubmit = e -> {
			e.preventDefault();
			save();
		}
		list.onclick = onListClick;
	}

	public function isOpen():Bool {
		return panel.style.display != "none";
	}

	public function toggle():Void {
		if (isOpen()) close();
		else open();
	}

	public function open():Void {
		if (!main.isAdmin()) return;
		panel.style.display = "";
		renderList();
		updatePreview();
		nameInput.focus();
	}

	public function close():Void {
		panel.style.display = "none";
		resetForm();
	}

	/** Called by `Main` after emote list changes. **/
	public function onEmotesUpdate():Void {
		final pending = pendingName;
		if (pending != null && getCustomEmotes().exists(e -> e.name == pending)) {
			resetForm();
			setStatus(Lang.get("emoteSaved").replace("$NAME", pending), false);
		}
		if (!isOpen()) return;
		renderList();
		updatePreview(false);
	}

	function getCustomEmotes():Array<Emote> {
		return main.getEmotes().filter(e -> e.custom == true);
	}

	function resetForm():Void {
		pendingName = null;
		saveBtn.disabled = false;
		nameInput.value = "";
		urlInput.value = "";
		textInput.value = "";
		clearFile();
		updatePreview();
	}

	function setFile(f:File):Void {
		final ext = getFileExtension(f);
		if (!fileExtensions.contains(ext)) {
			setStatus(Lang.get("emoteBadFileType").replace("$EXTS", fileExtensions.join(", ")), true);
			return;
		}
		final isResizableExt = ext == "png" || ext == "jpg" || ext == "jpeg";
		if (f.size > (isResizableExt ? MAX_RESIZABLE_FILE_SIZE : MAX_FILE_SIZE)) {
			setStatus(Lang.get("emoteFileTooBig").replace("$SIZE", '${MAX_FILE_SIZE / 1024 / 1024}'), true);
			return;
		}
		clearFile();
		file = f;
		checkStaticImage(f);
		// object url is kept alive, so test messages in chat still show it
		fileUrl = URL.createObjectURL(f);
		urlInput.value = "";
		urlInput.placeholder = f.name;
		if (nameInput.value.trim().length == 0) {
			final base = ~/[^\w-]+/g.replace(haxe.io.Path.withoutExtension(f.name), "");
			if (base.length > 0) nameInput.value = ':${base.substr(0, MAX_NAME_LENGTH - 2)}:';
		}
		updatePreview();
	}

	function clearFile():Void {
		file = null;
		fileUrl = null;
		isFileStatic = false;
		fileInput.value = "";
		urlInput.placeholder = Lang.get("emoteImageUrl");
	}

	/** Sets `isFileStatic` for png (if not animated) and jpg files. **/
	function checkStaticImage(f:File):Void {
		final ext = getFileExtension(f);
		if (ext == "jpg" || ext == "jpeg") {
			isFileStatic = true;
			return;
		}
		if (ext != "png") return;
		final promise:js.lib.Promise<js.lib.ArrayBuffer> = (cast f).arrayBuffer();
		promise.then(buffer -> {
			if (file != f) return;
			isFileStatic = !isAnimatedPng(new js.lib.Uint8Array(buffer));
			showMediaInfo();
		});
	}

	/** Animated png has `acTL` chunk before first `IDAT` chunk. **/
	static function isAnimatedPng(bytes:js.lib.Uint8Array):Bool {
		for (i in 0...bytes.length - 3) {
			final a = bytes[i], b = bytes[i + 1], c = bytes[i + 2], d = bytes[i + 3];
			if (a == "I".code && b == "D".code && c == "A".code && d == "T".code) return false;
			if (a == "a".code && b == "c".code && c == "T".code && d == "L".code) return true;
		}
		return false;
	}

	/** Size to downscale selected file to on upload, `null` if it is kept as is. **/
	function getResizeTarget():Null<{w:Int, h:Int}> {
		if (file == null || !resizeInput.checked || !isFileStatic) return null;
		final size = mediaSize ?? return null;
		final max = Math.max(size.w, size.h);
		if (max <= STANDARD_SIZE) return null;
		final scale = STANDARD_SIZE / max;
		return {
			w: Std.int(Math.max(1, Math.round(size.w * scale))),
			h: Std.int(Math.max(1, Math.round(size.h * scale)))
		};
	}

	/** Draws image `src` to canvas with `w`x`h` size, halving in steps for smoother result. **/
	static function resizeImage(
		src:String, w:Int, h:Int, type:String, callback:(blob:Null<js.html.Blob>) -> Void
	):Void {
		final img = document.createImageElement();
		img.onload = () -> {
			var source:Dynamic = img;
			var sw = img.naturalWidth;
			var sh = img.naturalHeight;
			while (sw / 2 >= w && sh / 2 >= h) {
				sw = Math.ceil(sw / 2);
				sh = Math.ceil(sh / 2);
				source = drawToCanvas(source, sw, sh);
			}
			final canvas = drawToCanvas(source, w, h);
			canvas.toBlob(blob -> callback(blob), type, 0.92);
		}
		img.onerror = () -> callback(null);
		img.src = src;
	}

	static function drawToCanvas(
		source:Dynamic, w:Int, h:Int
	):js.html.CanvasElement {
		final canvas = document.createCanvasElement();
		canvas.width = w;
		canvas.height = h;
		final ctx = canvas.getContext2d();
		ctx.imageSmoothingEnabled = true;
		(cast ctx).imageSmoothingQuality = "high";
		ctx.drawImage(source, 0, 0, w, h);
		return canvas;
	}

	static function getFileExtension(f:File):String {
		final ext = haxe.io.Path.extension(f.name).toLowerCase();
		if (fileExtensions.contains(ext)) return ext;
		return switch f.type {
			case "image/png": "png";
			case "image/jpeg": "jpg";
			case "image/gif": "gif";
			case "image/webp": "webp";
			case "image/avif": "avif";
			case "video/mp4": "mp4";
			case "video/webm": "webm";
			case _: ext;
		}
	}

	function getDraftImage():String {
		return fileUrl ?? urlInput.value.trim();
	}

	function isDraftVideo():Bool {
		if (file != null) return file.type.startsWith("video/");
		return Main.isVideoEmoteUrl(getDraftImage());
	}

	/** Returns error text for current form, or `null`. **/
	function validateDraft():Null<String> {
		final name = nameInput.value.trim();
		if (name.length == 0) return Lang.get("emoteNameEmpty");
		if (name.length > MAX_NAME_LENGTH) {
			return Lang.get("emoteNameTooLong").replace("$MAX", '$MAX_NAME_LENGTH');
		}
		if (badNameChars.match(name)) return Lang.get("emoteNameBadChars");
		if (main.getEmotes().exists(e -> e.name == name && e.custom != true)) {
			return Lang.get("emoteNameConfig").replace("$NAME", name);
		}
		final image = getDraftImage();
		if (image.length == 0) return Lang.get("emoteImageEmpty");
		if (file == null && !~/^(https?:\/\/[^\s<>"'`$\\]+|\/emotes\/[\w.-]+)$/.match(image)) {
			return Lang.get("emoteImageBadUrl");
		}
		return null;
	}

	function getPreviewText(name:String):String {
		final text = textInput.value.trim();
		return text.length > 0 ? text : '${Lang.get("emotePreviewDefault")} $name';
	}

	function updatePreview(clearStatus = true):Void {
		final name = nameInput.value.trim();
		final image = getDraftImage();
		final err = validateDraft();
		preview.textContent = "";
		mediaSize = null;
		if (clearStatus) setStatus("", false);
		if (name.length == 0 || image.length == 0) {
			preview.classList.add("empty");
			preview.textContent = Lang.get("emotePreviewHint");
			return;
		}
		preview.classList.remove("empty");
		final head = document.createDivElement();
		head.className = "head";
		final user = document.createElement("strong");
		user.className = "username";
		user.textContent = main.getName();
		head.appendChild(user);
		final text = document.createDivElement();
		text.className = "text";
		final filter = Main.createEmoteFilter(name, image, isDraftVideo());
		text.innerHTML = main.formatMessageText(getPreviewText(name), filter);
		preview.appendChild(head);
		preview.appendChild(text);

		final media = text.querySelector(".channel-emote");
		if (media != null) watchMedia(media);
		if (err != null) {
			setStatus(err, true);
		} else if (getCustomEmotes().exists(e -> e.name == name)) {
			setStatus(Lang.get("emoteWillReplace").replace("$NAME", name), false);
		}
	}

	/** Shows emote size or load error in status line. **/
	function watchMedia(media:Element):Void {
		if (media.tagName == "VIDEO") {
			final video:VideoElement = cast media;
			video.onloadedmetadata = () -> {
				mediaSize = {w: video.videoWidth, h: video.videoHeight};
				showMediaInfo();
			}
			video.onerror = () -> setStatus(Lang.get("emoteLoadError"), true);
		} else {
			final img:ImageElement = cast media;
			img.onload = () -> {
				mediaSize = {w: img.naturalWidth, h: img.naturalHeight};
				showMediaInfo();
			}
			img.onerror = () -> setStatus(Lang.get("emoteLoadError"), true);
		}
	}

	/** Size, file size and resize info, if status line is not used for something else. **/
	function showMediaInfo():Void {
		final size = mediaSize ?? return;
		if (status.textContent.length > 0 && !isInfoStatus) return;
		var text = '${size.w}×${size.h}';
		if (file != null) text += ', ${formatSize(file.size)}';
		final target = getResizeTarget();
		if (target != null) {
			text += ' → ${target.w}×${target.h}';
		} else if (file != null && resizeInput.checked && !isFileStatic
			&& Math.max(size.w, size.h) > STANDARD_SIZE) {
			text += ' (${Lang.get("emoteNotResized")})';
		}
		setStatus(text, false);
		isInfoStatus = true;
	}

	static function formatSize(bytes:Float):String {
		if (bytes < 1024) return '$bytes B';
		if (bytes < 1024 * 1024) return '${Math.round(bytes / 1024)} KB';
		return '${Math.round(bytes / 1024 / 1024 * 10) / 10} MB';
	}

	function setStatus(text:String, isError:Bool):Void {
		isInfoStatus = false;
		status.textContent = text;
		status.classList.toggle("error", isError && text.length > 0);
	}

	/** Shows local-only chat message rendered with draft emote. **/
	function testInChat():Void {
		final err = validateDraft();
		if (err != null) {
			setStatus(err, true);
			return;
		}
		final name = nameInput.value.trim();
		final filter = Main.createEmoteFilter(name, getDraftImage(), isDraftVideo());
		final div = main.addMessage(main.getName(), getPreviewText(name), null, filter);
		div.classList.add("emote-test-msg");
		final tag = document.createSpanElement();
		tag.className = "emote-test-tag";
		tag.textContent = Lang.get("emoteTestTag");
		tag.title = Lang.get("emoteTestTagDesc");
		div.querySelector(".head")?.appendChild(tag);
	}

	function save():Void {
		final err = validateDraft();
		if (err != null) {
			setStatus(err, true);
			return;
		}
		final name = nameInput.value.trim();
		if (file == null) {
			pendingName = name;
			main.send({
				type: AddEmote,
				addEmote: {
					name: name,
					image: urlInput.value.trim()
				}
			});
			return;
		}
		final file = file;
		final ext = getFileExtension(file);
		final target = getResizeTarget();
		if (target == null) {
			uploadFile(name, file, ext);
			return;
		}
		saveBtn.disabled = true;
		final type = ext == "png" ? "image/png" : "image/jpeg";
		resizeImage(fileUrl, target.w, target.h, type, blob -> {
			saveBtn.disabled = false;
			if (blob == null) {
				setStatus(Lang.get("emoteLoadError"), true);
				return;
			}
			uploadFile(name, blob, ext);
		});
	}

	function uploadFile(name:String, data:js.html.Blob, ext:String):Void {
		if (data.size > MAX_FILE_SIZE) {
			setStatus(Lang.get("emoteFileTooBig").replace("$SIZE", '${MAX_FILE_SIZE / 1024 / 1024}'), true);
			return;
		}
		final encode:String->String = (window : Dynamic).encodeURIComponent;
		final request = new XMLHttpRequest();
		request.open("POST", '/emote-upload?name=${encode(name)}&ext=$ext', true);
		request.setRequestHeader("x-client-uuid", main.settings.uuid ?? "");
		saveBtn.disabled = true;
		setStatus(Lang.get("emoteUploading"), false);
		request.upload.onprogress = e -> {
			if (!e.lengthComputable) return;
			setStatus('${Lang.get("emoteUploading")} ${Math.round(e.loaded / e.total * 100)}%', false);
		}
		request.onload = _ -> {
			saveBtn.disabled = false;
			final data:UploadResponse = try {
				Json.parse(request.responseText);
			} catch (e) {
				{info: 'HTTP ${request.status}', errorId: "parseError"};
			}
			if (data.errorId != null) {
				setStatus(data.info, true);
				return;
			}
			// list update can arrive before upload response
			if (getCustomEmotes().exists(e -> e.name == name)) {
				resetForm();
				setStatus(Lang.get("emoteSaved").replace("$NAME", name), false);
			} else {
				pendingName = name;
			}
		}
		request.onerror = _ -> {
			saveBtn.disabled = false;
			setStatus(Lang.get("emoteLoadError"), true);
		}
		request.send(data);
	}

	function renderList():Void {
		list.textContent = "";
		final emotes = getCustomEmotes();
		if (emotes.length == 0) {
			final empty = document.createDivElement();
			empty.className = "em-empty";
			empty.textContent = Lang.get("noCustomEmotes");
			list.appendChild(empty);
			return;
		}
		for (emote in emotes) {
			final item = document.createDivElement();
			item.className = "em-item";
			item.dataset.name = emote.name;
			final isVideo = Main.isVideoEmoteUrl(emote.image);
			final media = document.createElement(isVideo ? "video" : "img");
			if (isVideo) {
				final video:VideoElement = cast media;
				video.autoplay = true;
				video.loop = true;
				video.muted = true;
				video.src = emote.image;
			} else {
				(cast media : ImageElement).src = emote.image;
			}
			media.title = emote.image;
			final name = document.createSpanElement();
			name.className = "em-item-name";
			name.textContent = emote.name;
			final edit = document.createButtonElement();
			edit.className = "em-edit";
			edit.type = "button";
			edit.title = Lang.get("edit");
			edit.innerHTML = '<ion-icon name="create"></ion-icon>';
			final delete = document.createButtonElement();
			delete.className = "em-delete";
			delete.type = "button";
			delete.title = Lang.get("delete");
			delete.innerHTML = '<ion-icon name="close"></ion-icon>';
			item.appendChild(media);
			item.appendChild(name);
			item.appendChild(edit);
			item.appendChild(delete);
			list.appendChild(item);
		}
	}

	function onListClick(e:js.html.MouseEvent):Void {
		final target:Element = cast e.target;
		final btn = target.closest("button") ?? return;
		final item = btn.closest(".em-item") ?? return;
		final name = item.dataset.name;
		final emote = getCustomEmotes().find(e -> e.name == name) ?? return;
		if (btn.classList.contains("em-edit")) {
			clearFile();
			nameInput.value = emote.name;
			urlInput.value = emote.image;
			updatePreview();
			nameInput.focus();
		} else if (btn.classList.contains("em-delete")) {
			if (!window.confirm(Lang.get("emoteDeleteConfirm").replace("$NAME", name))) return;
			main.send({
				type: RemoveEmote,
				removeEmote: {name: name}
			});
		}
	}
}
