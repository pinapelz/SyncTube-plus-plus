package server;

import Types.Emote;
import haxe.Json;
import haxe.io.Path;
import js.node.Buffer;
import sys.FileSystem;
import sys.io.File;

/**
	Emotes added by admins at runtime.
	List is stored in `user/emotes.json`, uploaded files in `user/res/emotes/`
	(served as `/emotes/name.ext`).
**/
class CustomEmotes {
	public static inline var URL_DIR = "/emotes/";
	public static inline var MAX_FILE_SIZE = 8 * 1024 * 1024;
	public static inline var MAX_NAME_LENGTH = 32;
	public static final fileExtensions = ["png", "jpg", "jpeg", "gif", "webp", "avif", "mp4", "webm"];

	// emotes are inserted into chat html as is, so no quotes / tags / regex replacement tokens
	static final nameRegex = ~/^[^\s<>"'`&$\\]+$/;
	static final urlRegex = ~/^(https?:\/\/[^\s<>"'`$\\]+|\/emotes\/[\w.-]+)$/;

	public final filesDir:String;

	final jsonPath:String;
	final enabled:Bool;
	final baseEmotes:Array<Emote>;
	final emotes:Array<Emote> = [];

	public function new(userDir:String, baseEmotes:Array<Emote>, enabled:Bool) {
		jsonPath = '$userDir/emotes.json';
		filesDir = '$userDir/res/emotes';
		this.baseEmotes = baseEmotes.copy();
		this.enabled = enabled;
		if (!enabled) return;
		Utils.ensureDir(filesDir);
		load();
	}

	/** Config emotes followed by custom ones. **/
	public function getAll():Array<Emote> {
		final list = baseEmotes.copy();
		for (emote in emotes) {
			list.push({name: emote.name, image: emote.image, custom: true});
		}
		return list;
	}

	public function hasFileUrl(url:String):Bool {
		return url.startsWith(URL_DIR);
	}

	/** Returns error text or `null` if emote can be added. **/
	public function validate(name:String, image:String):Null<String> {
		return validateName(name) ?? validateImage(image);
	}

	function validateName(name:String):Null<String> {
		if (name.length == 0) return "Emote name is empty.";
		if (name.length > MAX_NAME_LENGTH) return 'Emote name is longer than $MAX_NAME_LENGTH chars.';
		if (!nameRegex.match(name)) {
			return "Emote name cannot contain spaces, quotes, <, >, &, $ or \\.";
		}
		if (baseEmotes.exists(e -> e.name == name)) {
			return 'Emote "$name" is defined in server config and cannot be replaced.';
		}
		return null;
	}

	function validateImage(image:String):Null<String> {
		if (!urlRegex.match(image)) return "Emote image must be http(s) link or uploaded file.";
		final ext = PathTools.urlExtension(image);
		if (hasFileUrl(image)) {
			if (!fileExtensions.contains(ext)) return 'Unsupported emote file type "$ext".';
			if (!FileSystem.exists(urlToPath(image))) return "Emote file is not found on server.";
		}
		return null;
	}

	/** Adds emote or replaces custom emote with same name. Returns error text or `null`. **/
	public function add(name:String, image:String):Null<String> {
		name = name.trim();
		image = image.trim();
		final err = validate(name, image);
		if (err != null) return err;
		final old = emotes.find(e -> e.name == name);
		if (old != null) {
			emotes.remove(old);
			if (old.image != image) removeUnusedFile(old.image);
		}
		emotes.push({name: name, image: image});
		save();
		return null;
	}

	/** Saves uploaded file and adds emote with it. Returns error text or `null`. **/
	public function addFile(name:String, ext:String, data:Buffer):Null<String> {
		name = name.trim();
		ext = ext.toLowerCase();
		if (!fileExtensions.contains(ext)) {
			return 'Unsupported emote file type "$ext" (supported: ${fileExtensions.join(", ")}).';
		}
		if (data.length == 0) return "Emote file is empty.";
		if (data.length > MAX_FILE_SIZE) return "Emote file is too big.";
		final err = validateName(name);
		if (err != null) return err;

		var baseName = ~/[^\w-]+/g.replace(name, "");
		if (baseName.length == 0) baseName = "emote";
		var fileName = '$baseName.$ext';
		var i = 2;
		while (FileSystem.exists('$filesDir/$fileName')) {
			fileName = '$baseName$i.$ext';
			i++;
		}
		Utils.ensureDir(filesDir);
		js.node.Fs.Fs.writeFileSync('$filesDir/$fileName', data);
		final addErr = add(name, URL_DIR + fileName);
		if (addErr != null) removeUnusedFile(URL_DIR + fileName);
		return addErr;
	}

	public function remove(name:String):Bool {
		final emote = emotes.find(e -> e.name == name) ?? return false;
		emotes.remove(emote);
		removeUnusedFile(emote.image);
		save();
		return true;
	}

	function urlToPath(url:String):String {
		return '$filesDir/${Path.withoutDirectory(url)}';
	}

	function removeUnusedFile(url:String):Void {
		if (!hasFileUrl(url)) return;
		if (emotes.exists(e -> e.image == url)) return;
		final path = urlToPath(url);
		try {
			if (FileSystem.exists(path)) FileSystem.deleteFile(path);
		} catch (e) {
			trace('Cannot remove emote file $path: $e');
		}
	}

	function load():Void {
		if (!FileSystem.exists(jsonPath)) return;
		final list:Array<Emote> = try {
			Json.parse(File.getContent(jsonPath));
		} catch (e) {
			trace('Warning: cannot parse $jsonPath: $e');
			return;
		}
		for (emote in list) {
			if (emote.name == null || emote.image == null) continue;
			final err = validate(emote.name, emote.image);
			if (err != null) {
				trace('Warning: custom emote "${emote.name}" skipped: $err');
				continue;
			}
			if (emotes.exists(e -> e.name == emote.name)) continue;
			emotes.push({name: emote.name, image: emote.image});
		}
	}

	function save():Void {
		if (!enabled) return;
		File.saveContent(jsonPath, Json.stringify(emotes, "\t"));
	}
}
