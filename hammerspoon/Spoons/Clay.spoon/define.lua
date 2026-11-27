-- Floating dictionary panel. The panel is a web view that renders
-- define.html, which talks back to this module over a message port.
--
-- A word is looked up in every language in define.languages and the panel
-- shows one tab per language that knows it. Autocomplete and spelling
-- corrections come from the macOS spell checker, meanings come from the
-- dictionaries installed for Dictionary.app, and translations come from
-- Google Translate. The macOS parts are read through JavaScript for
-- Automation run inside Hammerspoon.
--
-- define.actions are buttons shown next to the search field. They act on the
-- word on screen, for example to save it somewhere.

---@class clay.DefineLanguage
---@field code string two letter language code, such as "nl". The spell checker and Google Translate use it
---@field name string the tab title, such as "Dutch"
---@field dictionary string? JavaScript regular expression matched against the names of the Dictionary.app dictionaries. Every match is searched. define:dictionaryNames() lists the names
---@field thesaurus string? the same, for a thesaurus in Oxford markup
---@field layout string? "oxford" when the dictionaries use the Oxford markup the panel knows how to lay out. Any other dictionary is shown in its own Dictionary.app style
---@field translate boolean? true shows the Google Translate translations of the word into this language. A word that already is in this language is translated into define.translateBack

---@class clay.DefineAction
---@field label string the button text
---@field fn fun(word: string, done: fun(ok: boolean, message: string?)) does the work and calls done, the message is shown on the button for a moment

---@class clay.Define
---@field languages clay.DefineLanguage[]
---@field actions clay.DefineAction[]
local define = {}

local PANEL_SIZE = hs.geometry.size(1040, 640)
local SCREEN_MARGIN = 60
local MESSAGE_PORT = "define"
local MAX_GUESSES = 6
local MAX_COMPLETIONS = 12
local MAX_NOT_FOUND_SUGGESTIONS = 8
local TRANSLATE_URL = "https://translate.googleapis.com/translate_a/single"

local PAGE_PATH = hs.spoons.resourcePath("define.html")
local onShutdown = dofile(hs.spoons.resourcePath("on_shutdown.lua"))

define.english = {
	code = "en",
	name = "English",
	dictionary = "New Oxford American Dictionary",
	thesaurus = "Oxford American Writer.s Thesaurus",
	layout = "oxford",
}

define.languages = { define.english }
define.actions = {}

-- The language a word is translated into when it already is in the language
-- of the tab.
define.translateBack = "en"

-- Asks the macOS spell checker about one piece of text in several languages
-- and returns a JSON string with whether it is misspelled in all of them,
-- likely corrections, and ranked completions of it as a word prefix. Languages
-- the spell checker does not know are skipped, and "unchecked" tells that the
-- text has letters only such a language would use, so "misspelled" says
-- nothing about it. The placeholders are the text as a JavaScript string
-- literal, the language codes as a JSON list, then the two list limits.
local SPELL_SCRIPT = [[
ObjC.import("AppKit");
(function (text, codes, maxGuesses, maxCompletions) {
	function toArray(list) {
		var items = [];
		if (!list || list.isNil()) {
			return items;
		}
		for (var i = 0; i < list.count; i++) {
			items.push(ObjC.unwrap(list.objectAtIndex(i)));
		}
		return items;
	}
	// Takes one item from each list in turn, so every language gets a share of the limit.
	function interleave(lists, limit) {
		var items = [];
		var seen = {};
		for (var i = 0; items.length < limit; i++) {
			var added = false;
			lists.forEach(function (list) {
				if (i >= list.length) {
					return;
				}
				added = true;
				var key = list[i].toLowerCase();
				if (!seen[key] && items.length < limit) {
					seen[key] = true;
					items.push(list[i]);
				}
			});
			if (!added) {
				break;
			}
		}
		return items;
	}
	var checker = $.NSSpellChecker.sharedSpellChecker;
	var known = toArray(checker.availableLanguages);
	var str = $(text);
	var range = $.NSMakeRange(0, str.length);
	var misspelled = true;
	var checked = 0;
	var guesses = [];
	var completions = [];
	codes.forEach(function (code) {
		if (known.indexOf(code) < 0) {
			return;
		}
		checked += 1;
		var wordCount = Ref();
		var bad = checker.checkSpellingOfStringStartingAtLanguageWrapInSpellDocumentWithTagWordCount(
			str, 0, code, false, 0, wordCount
		);
		if (bad.length === 0) {
			misspelled = false;
		}
		guesses.push(toArray(checker.guessesForWordRangeInStringLanguageInSpellDocumentWithTag(range, str, code, 0)));
		completions.push(toArray(checker.completionsForPartialWordRangeInStringLanguageInSpellDocumentWithTag(range, str, code, 0)));
	});
	// Letters past the Latin blocks belong to a script such as Arabic or Cyrillic.
	var otherScript = /[\u0250-\uffff]/.test(text);
	return JSON.stringify({
		text: text,
		misspelled: checked > 0 && misspelled,
		unchecked: checked === 0 || (checked < codes.length && otherScript),
		guesses: interleave(guesses, maxGuesses),
		completions: interleave(completions, maxCompletions),
	});
})(%s, %s, %d, %d)
]]

-- Looks a word up in the Dictionary.app dictionaries of several languages and
-- returns a JSON string with, for each language, the matching records of each
-- of its dictionaries under "dictionaries" and of its thesaurus under
-- "thesaurus". Oxford layout records come as entry XML and the others as a
-- web page in the Dictionary.app style. Records whose headword is the word
-- itself win; when none match that way, every record the dictionary returned
-- is kept, which is how an inflected form such as "ran" reaches "run". The
-- placeholders are the word as a JavaScript string literal and the languages
-- as a JSON list.
local DICTIONARY_SCRIPT = [=[
ObjC.import("CoreServices");
ObjC.bindFunction("DCSCopyAvailableDictionaries", ["id", []]);
ObjC.bindFunction("DCSDictionaryGetName", ["id", ["id"]]);
ObjC.bindFunction("DCSCopyRecordsForSearchString", ["id", ["id", "id", "unsigned long", "unsigned long"]]);
ObjC.bindFunction("DCSRecordCopyData", ["id", ["id", "unsigned long"]]);
ObjC.bindFunction("DCSRecordGetHeadword", ["id", ["id"]]);
(function (word, languages) {
	var EXACT_MATCH = 0;
	var XML_FORMAT = 0;
	var STYLED_PAGE_FORMAT = 2;
	function text(value) {
		return value && !value.isNil() ? value.js : "";
	}
	function recordsOf(dictionary, format) {
		var list = $.DCSCopyRecordsForSearchString(dictionary, $(word), EXACT_MATCH, 0);
		var records = [];
		if (!list || list.isNil()) {
			return records;
		}
		for (var i = 0; i < list.count; i++) {
			var record = list.objectAtIndex(i);
			var item = { headword: text($.DCSRecordGetHeadword(record)) };
			if (format === XML_FORMAT) {
				item.xml = text($.DCSRecordCopyData(record, format));
			} else {
				item.html = text($.DCSRecordCopyData(record, format));
			}
			records.push(item);
		}
		var wanted = word.toLowerCase();
		var same = records.filter(function (r) { return r.headword.toLowerCase() === wanted; });
		return same.length > 0 ? same : records;
	}
	var installed = [];
	var all = $.DCSCopyAvailableDictionaries().allObjects;
	for (var i = 0; i < all.count; i++) {
		var dictionary = all.objectAtIndex(i);
		installed.push({ name: text($.DCSDictionaryGetName(dictionary)), dictionary: dictionary });
	}
	function search(pattern, format) {
		var found = [];
		if (!pattern) {
			return found;
		}
		var regex = new RegExp(pattern);
		installed.forEach(function (entry) {
			if (!regex.test(entry.name)) {
				return;
			}
			var records = recordsOf(entry.dictionary, format);
			if (records.length > 0) {
				found.push({ name: entry.name, records: records });
			}
		});
		return found;
	}
	var result = { word: word, languages: [] };
	languages.forEach(function (language) {
		var oxford = language.layout === "oxford";
		var thesaurus = [];
		search(language.thesaurus, XML_FORMAT).forEach(function (found) {
			thesaurus = thesaurus.concat(found.records);
		});
		result.languages.push({
			code: language.code,
			dictionaries: search(language.dictionary, oxford ? XML_FORMAT : STYLED_PAGE_FORMAT),
			thesaurus: thesaurus,
		});
	});
	return JSON.stringify(result);
})(%s, %s)
]=]

-- Returns the names of the installed Dictionary.app dictionaries as a JSON list.
local DICTIONARY_NAMES_SCRIPT = [=[
ObjC.import("CoreServices");
ObjC.bindFunction("DCSCopyAvailableDictionaries", ["id", []]);
ObjC.bindFunction("DCSDictionaryGetName", ["id", ["id"]]);
(function () {
	var names = [];
	var all = $.DCSCopyAvailableDictionaries().allObjects;
	for (var i = 0; i < all.count; i++) {
		names.push($.DCSDictionaryGetName(all.objectAtIndex(i)).js);
	}
	return JSON.stringify(names.sort());
})()
]=]

local log = hs.logger.new("define", "info")

define.webview = nil
define.speaker = nil
define.lookupSeq = 0
define.previousWindow = nil

onShutdown(function()
	if define.webview then
		define.webview:delete()
	end
end)

local function readPage()
	local file, err = io.open(PAGE_PATH, "r")
	if not file then
		error("define page missing: " .. tostring(err))
	end
	local html = file:read("a")
	file:close()
	return html
end

local function jsString(text)
	local escaped = text:gsub('[%c"\\]', function(c)
		return string.format("\\u%04x", c:byte())
	end)
	return '"' .. escaped .. '"'
end

local function runScript(script, label)
	local ok, result = hs.osascript.javascript(script)
	if not ok or type(result) ~= "string" then
		log.wf("%s failed: %s", label, tostring(result))
		return nil
	end
	return hs.json.decode(result)
end

-- Adds a language to look words up in. Its tab comes after the ones added before it.
---@param language clay.DefineLanguage
function define:addLanguage(language)
	table.insert(self.languages, language)
	return self
end

-- Adds a button that acts on the word on screen.
---@param action clay.DefineAction
function define:addAction(action)
	table.insert(self.actions, action)
	return self
end

-- Returns the names of the installed Dictionary.app dictionaries, which is
-- what the dictionary and thesaurus of a language are matched against. More
-- dictionaries are turned on in the settings of Dictionary.app.
function define:dictionaryNames()
	return runScript(DICTIONARY_NAMES_SCRIPT, "dictionary names") or {}
end

function define:languageCodes()
	local codes = {}
	for _, language in ipairs(self.languages) do
		table.insert(codes, language.code)
	end
	return codes
end

-- Returns the spell checker's view of text as a table with the keys text,
-- misspelled, unchecked, guesses and completions, or nil when the check fails.
function define:spellCheck(text)
	local codes = hs.json.encode(self:languageCodes())
	local script = string.format(SPELL_SCRIPT, jsString(text), codes, MAX_GUESSES, MAX_COMPLETIONS)
	return runScript(script, "spell check")
end

-- Returns the dictionary and thesaurus records for word as a table with the
-- keys word and languages, or nil when the lookup fails.
function define:dictionaryLookup(word)
	local script = string.format(DICTIONARY_SCRIPT, jsString(word), hs.json.encode(self.languages))
	return runScript(script, "dictionary lookup")
end

function define:sendToPage(fn, payload)
	if not self.webview then
		return
	end
	local script = "window.defineApp && defineApp." .. fn .. "(" .. hs.json.encode(payload) .. ")"
	self.webview:evaluateJavaScript(script, function(_, err)
		if err and err.code ~= 0 then
			log.wf("page call %s failed: %s", fn, hs.inspect(err))
		end
	end)
end

-- WordSet keeps words in insertion order with one entry per word, ignoring
-- letter case.
local WordSet = {}
WordSet.__index = WordSet

function WordSet.new()
	return setmetatable({ words = {}, seen = {} }, WordSet)
end

function WordSet:add(word)
	if type(word) ~= "string" or word == "" then
		return
	end
	local key = word:lower()
	if self.seen[key] then
		return
	end
	self.seen[key] = true
	table.insert(self.words, word)
end

function WordSet:addAll(words)
	if type(words) ~= "table" then
		return
	end
	for _, word in ipairs(words) do
		self:add(word)
	end
end

function WordSet:list(limit)
	return { table.unpack(self.words, 1, math.min(#self.words, limit)) }
end

function define:suggestionsFor(word)
	local suggestions = WordSet.new()
	local spelling = self:spellCheck(word)
	if spelling then
		suggestions:addAll(spelling.guesses)
		suggestions:addAll(spelling.completions)
	end
	return suggestions:list(MAX_NOT_FOUND_SUGGESTIONS)
end

-- Asks Google Translate for word in the target language and calls done with
-- its reply, or with nil when the request fails. The reply has the detected
-- language of the word under "src", the translation under "sentences" and the
-- alternatives by part of speech under "dict".
local function fetchTranslation(word, target, done)
	local url = TRANSLATE_URL
		.. "?client=gtx&sl=auto&dt=t&dt=bd&dj=1&tl="
		.. hs.http.encodeForQuery(target)
		.. "&q="
		.. hs.http.encodeForQuery(word)
	hs.http.asyncGet(url, nil, function(status, body)
		local reply = nil
		if status == 200 then
			local ok, decoded = pcall(hs.json.decode, body)
			reply = ok and decoded or nil
		end
		if not reply then
			log.wf("translating %s to %s failed with status %s", word, target, tostring(status))
		end
		done(reply)
	end)
end

-- Sends the page the translation of word for the tab of language. A word that
-- already is in that language is translated into define.translateBack.
function define:translate(word, language, seq)
	local function send(reply, target)
		if seq ~= self.lookupSeq then
			return
		end
		self:sendToPage("onTranslation", {
			word = word,
			code = language.code,
			target = target,
			failed = reply == nil,
			translation = reply,
		})
	end
	fetchTranslation(word, language.code, function(reply)
		local back = self.translateBack
		if reply and reply.src == language.code and back ~= language.code then
			fetchTranslation(word, back, function(backReply)
				send(backReply, back)
			end)
			return
		end
		send(reply, language.code)
	end)
end

-- Looks word up in every language. The dictionary records go to the page
-- right away and each translation follows when Google Translate answers.
function define:lookup(word)
	self.lookupSeq = self.lookupSeq + 1
	local seq = self.lookupSeq
	local result = self:dictionaryLookup(word)
	local recordsByCode = {}
	for _, found in ipairs(result and result.languages or {}) do
		recordsByCode[found.code] = found
	end

	local payload = { word = word, languages = {} }
	local known = false
	for _, language in ipairs(self.languages) do
		local found = recordsByCode[language.code] or {}
		local tab = {
			code = language.code,
			name = language.name,
			layout = language.layout or "page",
			dictionaries = found.dictionaries or {},
			thesaurus = found.thesaurus or {},
			translate = language.translate == true,
		}
		if #tab.dictionaries > 0 or #tab.thesaurus > 0 then
			known = true
		end
		table.insert(payload.languages, tab)
	end
	if not known then
		payload.suggestions = self:suggestionsFor(word)
	end
	self:sendToPage("onResult", payload)

	for _, language in ipairs(self.languages) do
		if language.translate then
			self:translate(word, language, seq)
		end
	end
end

-- Runs the action the page asked for and tells the page how it went.
function define:runAction(index, word)
	local action = self.actions[index]
	if not action or word == "" then
		return
	end
	local function done(ok, message)
		self:sendToPage("onActionDone", { index = index, ok = ok == true, message = message })
	end
	local ok, err = pcall(action.fn, word, done)
	if not ok then
		log.ef("action %s failed: %s", action.label, tostring(err))
		done(false, "Failed")
	end
end

function define:actionLabels()
	local labels = {}
	for _, action in ipairs(self.actions) do
		table.insert(labels, action.label)
	end
	return labels
end

function define:suggest(text, seq)
	local spelling = self:spellCheck(text)
	if not spelling then
		return
	end
	spelling.seq = seq
	self:sendToPage("onSuggest", spelling)
end

function define:speak(word)
	if not self.speaker then
		self.speaker = hs.speech.new()
	end
	if self.speaker:isSpeaking() then
		self.speaker:stop()
	end
	self.speaker:speak(word)
end

function define:onMessage(body)
	if type(body) ~= "table" then
		return
	end
	if body.type == "suggest" then
		self:suggest(tostring(body.text or ""), body.seq)
	elseif body.type == "lookup" then
		self:lookup(tostring(body.word or ""))
	elseif body.type == "action" then
		self:runAction(tonumber(body.index) or 0, tostring(body.word or ""))
	elseif body.type == "speak" then
		self:speak(tostring(body.word or ""))
	elseif body.type == "close" then
		self:hide(true)
	elseif body.type == "open" and type(body.url) == "string" then
		hs.urlevent.openURL(body.url)
	end
end

function define:createPanel()
	local controller = hs.webview.usercontent.new(MESSAGE_PORT):setCallback(function(message)
		self:onMessage(message.body)
	end)
	self.webview = hs.webview
		.new(hs.geometry.rect(0, 0, PANEL_SIZE.w, PANEL_SIZE.h), { developerExtrasEnabled = false }, controller)
		:windowStyle(hs.webview.windowMasks.borderless)
		:allowTextEntry(true)
		:transparent(true)
		:shadow(true)
		:level(hs.drawing.windowLevels.floating)
		:behaviorAsLabels({ "moveToActiveSpace", "transient" })
		:windowCallback(function(action, _, focused)
			if action == "focusChange" and focused == false and self.webview and self.webview:isVisible() then
				self:hide(false)
			end
		end)
	self.webview:html(readPage())
end

function define:show()
	if not self.webview then
		self:createPanel()
	end
	self.previousWindow = hs.window.focusedWindow()
	local screen = hs.screen.mainScreen():frame()
	local width = math.min(PANEL_SIZE.w, screen.w - SCREEN_MARGIN)
	local height = math.min(PANEL_SIZE.h, screen.h - SCREEN_MARGIN)
	local frame = hs.geometry.rect(0, 0, width, height)
	frame.center = hs.geometry.point(screen.center.x, screen.y + screen.h * 0.45)
	self.webview:frame(frame)
	self.webview:show():bringToFront()
	self.webview:hswindow():focus()
	self:sendToPage("onShow", { actions = self:actionLabels() })
end

-- Hides the panel. restoreFocus puts the window that was active before the
-- panel opened back in front.
function define:hide(restoreFocus)
	if not self.webview then
		return
	end
	self.webview:hide()
	if restoreFocus and self.previousWindow then
		self.previousWindow:focus()
	end
	self.previousWindow = nil
end

function define:toggle()
	if self.webview and self.webview:isVisible() then
		self:hide(true)
		return
	end
	self:show()
end

return define
