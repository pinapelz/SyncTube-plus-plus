package client;

import Types.PlayerType;

typedef ClientSettings = {
	var version:Int;
	var uuid:Null<String>;
	var name:String;
	var hash:String;
	var chatSize:Float;
	var synchThreshold:Int;
	var isSwapped:Bool;
	var isUserListHidden:Bool;
	var latestLinks:Array<String>;
	var latestSubs:Array<String>;
	var hotkeysEnabled:Bool;
	var pageFullscreen:Bool;
	var fullscreenAction:Bool;
	var showHintList:Bool;
	var chatOverlay:ChatOverlayMode;
	var checkboxes:Array<{id:String, checked:Null<Bool>}>;
	var checkedCache:Array<PlayerType>;
}

enum abstract ChatOverlayMode(String) {
	/** Flying comments across the video. **/
	var Flying = "flying";
	/** Syncplay-like messages with usernames in the top-left corner. **/
	var TopLeft = "topleft";
	var Off = "off";
}
