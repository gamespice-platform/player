class_name GSPlayerRoster
extends Node

## Who is in the session, authoritatively on one machine and mirrored on the rest.
##
## [b]One roster, and everything else reads it.[/b] Before this existed, a team lived in
## GameSpice Match, a class lived in GameSpice Loadout, an alive flag lived in GameSpice Spectate and a key
## lived in GameSpice Stats — four dictionaries keyed the same way, updated from four places,
## and disagreeing about a player who reconnected. This is the row they all read.
##
## [b]And it is a [Node] with an [member authoritative] flag, not a singleton.[/b] A
## listen server holds the real one and the client half of the same process holds a
## mirror; an autoload could hold only one of them. A mirror decides nothing: every
## mutator on a mirror is refused and says so, because a client that can quietly assign
## itself to a team is a client that will.
##
## [codeblock]
## var roster := GSPlayerRoster.new()
## roster.config = GSPlayerConfig.new()
## add_child(roster)
##
## roster.join("ada", "Ada", peer_id, tick)
## roster.set_team("ada", &"blue")
## roster.set_alive("ada", true)
##
## for record in roster.records():
##     print(record.describe())
## [/codeblock]

const CHANNEL := "player.roster"

## Registry name, so anything can find the session's roster without a scene path.
const SERVICE := &"gs_player_roster"

## Somebody joined for the first time.
signal joined(record: GSPlayerRecord)

## Somebody came back inside the reconnect window, with everything they had.
signal rejoined(record: GSPlayerRecord)

## Somebody's connection dropped. Their seat is held; see [signal removed].
signal disconnected(key: String, tick: int)

## Somebody's record is gone: they left, they were removed, or the window expired.
signal removed(key: String, reason: StringName)

## A field changed. [param field] is the property name, for a HUD that redraws one row.
signal changed(key: String, field: StringName)

## Somebody entered or left the world.
signal alive_changed(key: String, alive: bool)

## Whether this instance decides, or is told.
##
## The server's is true; every mirror's is false, and every mutator on a mirror is
## refused with [constant GSError.CODE_FORBIDDEN].
@export var authoritative: bool = true

@export var config: GSPlayerConfig = null

## Whether to register in [GSRegistry] under [constant SERVICE].
@export var register_service: bool = true

var _records: Dictionary = {}

static var _sim: Object = ClassDB.instantiate(&"GSSimRoster")

## Insertion order, so [method keys] is stable across machines.
##
## A [Dictionary]'s order is an implementation detail and two machines iterating one in
## a different order produce scoreboards that disagree about who is first — which reads
## as a sorting bug in the UI rather than as this.
var _order: PackedStringArray = PackedStringArray()


func _ready() -> void:
	if config == null:
		config = GSPlayerConfig.new()

	if register_service and authoritative:
		GSRegistry.register(SERVICE, self)


# --- Membership -------------------------------------------------------------

## Adds somebody, or brings back a held seat.
##
## Returns the [GSPlayerRecord] on success. Refuses a full session with
## [constant GSError.CODE_QUOTA], which a server turns into a connect refusal a client
## can actually display.
func join(key: String, display_name: String = "", peer_id: int = 0, tick: int = 0) -> GSResult:
	if not authoritative:
		return _refuse_mirror("join")

	if key == "":
		return GSResult.fail(GSError.CODE_INVALID, "A player with no key cannot be filed.")

	if _records.has(key):
		var existing: GSPlayerRecord = _records[key]

		if existing.connected():
			return GSResult.fail(
				GSError.CODE_STATE,
				"'%s' is already in the session." % key,
				"A second join for a connected key is a bug in the caller, not a "
				+ "reconnect — a reconnect arrives after a drop."
			)

		# The reconnect path. Everything they had is still here, which is the entire
		# reason a dropped record is held rather than deleted.
		existing.disconnected_tick = -1
		existing.reconnected_tick = tick
		existing.peer_id = peer_id

		if display_name != "":
			existing.display_name = _unique_name(display_name, key)

		if not config.restore_on_reconnect:
			existing.team = config.default_team
			existing.player_class = config.default_class
			existing.spawn_count = 0
			existing.death_count = 0

		GSLog.info(CHANNEL, "rejoined", {"key": key, "peer": peer_id})
		rejoined.emit(existing)
		return GSResult.success(existing)

	var full := _capacity_refusal(false)

	if full != null:
		return GSResult.failure(full)

	var record := GSPlayerRecord.make(key, _unique_name(display_name, key), peer_id)
	record.joined_tick = tick
	record.reconnected_tick = tick
	record.team = config.default_team
	record.player_class = config.default_class

	_records[key] = record
	_order.append(key)

	GSLog.info(CHANNEL, "joined", {"key": key, "name": record.display_name, "peer": peer_id})
	joined.emit(record)
	return GSResult.success(record)


# hot-script: rules one call per bot added to the session
## Adds a bot. Same record, counted against its own cap.
func join_bot(key: String, display_name: String = "", tick: int = 0) -> GSResult:
	if not authoritative:
		return _refuse_mirror("join_bot")

	var held := get_record(key)

	if held != null and not held.bot:
		return GSResult.fail(GSError.CODE_STATE, "That key is a person's seat, not a bot's.")

	var full := _capacity_refusal(true)

	if full != null:
		return GSResult.failure(full)

	var res := join(key, display_name, 0, tick)

	if res.ok:
		(res.value as GSPlayerRecord).bot = true
		changed.emit(key, &"bot")

	return res


## Marks somebody as dropped, holding their seat for the reconnect window.
##
## [b]Not the same as leaving.[/b] A player whose connection hiccups mid-round and comes
## back to an empty scoreboard has, from their side, been punished for their router.
## Zero-second windows collapse this into [method remove] and a lobby wants that.
func note_disconnected(key: String, tick: int = 0) -> GSResult:
	if not authoritative:
		return _refuse_mirror("note_disconnected")

	if not _records.has(key):
		return GSResult.fail(GSError.CODE_INVALID, "No such player: '%s'." % key)

	if config.reconnect_window_ticks() <= 0:
		return remove(key, &"disconnected")

	var record: GSPlayerRecord = _records[key]
	record.disconnected_tick = tick
	record.peer_id = 0
	record.alive = false

	GSLog.info(CHANNEL, "disconnected", {"key": key, "tick": tick})
	disconnected.emit(key, tick)
	alive_changed.emit(key, false)
	return GSResult.success(record)


## Drops a record entirely.
func remove(key: String, reason: StringName = &"left") -> GSResult:
	if not authoritative:
		return _refuse_mirror("remove")

	if not _records.has(key):
		return GSResult.fail(GSError.CODE_INVALID, "No such player: '%s'." % key)

	_records.erase(key)

	var index := _order.find(key)
	if index >= 0:
		_order.remove_at(index)

	GSLog.info(CHANNEL, "removed", {"key": key, "reason": String(reason)})
	removed.emit(key, reason)
	return GSResult.success(null)


## Drops every held seat whose window has expired. Call once a tick, or once a second.
##
## Returns the keys it dropped. Necessary for the same reason
## [code]GSSpawnProtection.advance[/code] is: a window that is only ever checked when
## somebody tries to rejoin is a window that never expires, and the roster grows for the
## whole uptime of the server.
func advance(tick: int) -> PackedStringArray:
	return _sim.call(&"advance", self, tick)  # perf-lint: allow dynamic_call a native class reached by name


# --- Fields -----------------------------------------------------------------

func set_team(key: String, team: StringName) -> GSResult:
	return _set_field(key, &"team", team)


func set_class(key: String, player_class: StringName) -> GSResult:
	return _set_field(key, &"player_class", player_class)


func set_char(key: String, char_id: StringName) -> GSResult:
	return _set_field(key, &"char_id", char_id)


func set_display_name(key: String, display_name: String) -> GSResult:
	return _set_field(key, &"display_name", _unique_name(display_name, key))


## Cleans a name and, when the session forbids duplicates, makes it unique.
##
## [b]It appends rather than refusing, and the difference is the whole reason the
## setting is worth having.[/b] Refusing means telling somebody their name is taken —
## possibly by a held seat belonging to a player who left ten minutes ago — and leaving
## them to invent another one at a connect screen. "Ada (2)" is the answer every chat
## system reached decades ago.
##
## [param key] is excluded from the comparison so that renaming yourself to the name you
## already have is not a collision with yourself.
func _unique_name(raw: String, key: String) -> String:
	var name := config.clean_name(raw)

	if config.allow_duplicate_names:
		return name

	if not _name_taken(name, key):
		return name

	for n in range(2, 100):
		var candidate := "%s (%d)" % [name, n]
		if not _name_taken(candidate, key):
			return candidate

	# A hundred people called the same thing. The key is unique by construction, so
	# this terminates rather than looping, and it is visibly odd rather than silently
	# identical — which is what somebody debugging it needs.
	return "%s (%s)" % [name, key]


func _name_taken(name: String, except_key: String) -> bool:
	for other in _order:
		if other == except_key:
			continue

		if (_records[other] as GSPlayerRecord).display_name == name:
			return true

	return false


func set_meta_value(key: String, field: String, value: Variant) -> GSResult:
	if not authoritative:
		return _refuse_mirror("set_meta_value")

	var record := get_record(key)

	if record == null:
		return GSResult.fail(GSError.CODE_INVALID, "No such player: '%s'." % key)

	if GSValue.same(record.meta.get(field, null), value):
		return GSResult.success(record)

	record.meta[field] = value
	changed.emit(key, StringName(field))
	return GSResult.success(record)


## Marks somebody as in or out of the world, counting spawns and deaths.
##
## The counters are here rather than in the caller because every caller would otherwise
## keep its own, and two of them would disagree about a player who was killed by a
## trigger rather than by a person.
func set_alive(key: String, alive: bool) -> GSResult:
	if not authoritative:
		return _refuse_mirror("set_alive")

	var record := get_record(key)

	if record == null:
		return GSResult.fail(GSError.CODE_INVALID, "No such player: '%s'." % key)

	if record.alive == alive:
		return GSResult.success(record)

	record.alive = alive

	if alive:
		record.spawn_count += 1
	else:
		record.death_count += 1

	alive_changed.emit(key, alive)
	changed.emit(key, &"alive")
	return GSResult.success(record)


# --- Reading ----------------------------------------------------------------

func has_player(key: String) -> bool:
	return _records.has(key)


# hot-script: hook a game may override it: anim_driver.rs and. Per-tick work here: WRITE IT IN RUST.
func get_record(key: String) -> GSPlayerRecord:
	return _records.get(key, null)


## Every key, in join order.
func keys() -> PackedStringArray:
	return _order.duplicate()


func records() -> Array[GSPlayerRecord]:
	var out: Array[GSPlayerRecord] = []

	for key in _order:
		out.append(_records[key])

	return out


func count() -> int:
	return _records.size()


func connected_count() -> int:
	var n := 0

	for record in records():
		if record.connected():
			n += 1

	return n


func bot_count() -> int:
	var n := 0

	for record in records():
		if record.bot:
			n += 1

	return n


func alive_count() -> int:
	var n := 0

	for record in records():
		if record.alive:
			n += 1

	return n


## Everybody on a side, in join order.
func team_keys(team: StringName) -> PackedStringArray:
	var out := PackedStringArray()

	for key in _order:
		if (_records[key] as GSPlayerRecord).team == team:
			out.append(key)

	return out


func alive_keys() -> PackedStringArray:
	var out := PackedStringArray()

	for key in _order:
		if (_records[key] as GSPlayerRecord).alive:
			out.append(key)

	return out


## The key a peer id belongs to, or "".
##
## A linear scan on purpose: a reverse index is a second copy of the truth, and the one
## place it would help — a packet arriving from a peer — is already doing more work than
## this per packet.
func key_of_peer(peer_id: int) -> String:
	if peer_id == 0:
		return ""

	for key in _order:
		if (_records[key] as GSPlayerRecord).peer_id == peer_id:
			return key

	return ""


func is_full() -> bool:
	return _capacity_refusal(false) != null


# --- Mirroring --------------------------------------------------------------

## The whole roster, for a client that just connected.
func to_wire() -> Dictionary:
	var rows: Array = []

	for record in records():
		rows.append(record.to_dict())

	return {"players": rows}


## One row, for a change.
func row_to_wire(key: String) -> Dictionary:
	var record := get_record(key)
	return record.to_dict() if record != null else {}


## Replaces a mirror's contents wholesale.
##
## Refused on an authoritative roster. A server that can be told what its own roster is
## by a packet is a server with no roster at all.
func apply_wire(payload: Dictionary) -> GSResult:
	if authoritative:
		return GSResult.fail(
			GSError.CODE_FORBIDDEN,
			"An authoritative roster is not told what it contains.",
			"Set authoritative = false on the mirror, or stop sending it wire updates."
		)

	var rows: Variant = payload.get("players", [])

	if not (rows is Array):
		return GSResult.fail(GSError.CODE_PARSE, "A roster payload has no player list.")

	_records.clear()
	_order = PackedStringArray()

	for row: Variant in rows as Array:
		if not (row is Dictionary):
			continue

		var record := GSPlayerRecord.from_dict(row as Dictionary)

		if record.key == "":
			continue

		_records[record.key] = record
		_order.append(record.key)

	return GSResult.success(_records.size())


## Applies one changed row to a mirror, adding it if it is new.
func apply_row(row: Dictionary) -> GSResult:
	if authoritative:
		return GSResult.fail(
			GSError.CODE_FORBIDDEN, "An authoritative roster is not told what it contains."
		)

	var record := GSPlayerRecord.from_dict(row)

	if record.key == "":
		return GSResult.fail(GSError.CODE_PARSE, "A roster row has no key.")

	var existed := _records.has(record.key)
	var was_alive := existed and (_records[record.key] as GSPlayerRecord).alive

	_records[record.key] = record

	if not existed:
		_order.append(record.key)
		joined.emit(record)
	else:
		changed.emit(record.key, &"row")

	if was_alive != record.alive:
		alive_changed.emit(record.key, record.alive)

	return GSResult.success(record)


## Removes a row on a mirror.
func drop_row(key: String) -> GSResult:
	if authoritative:
		return GSResult.fail(
			GSError.CODE_FORBIDDEN, "An authoritative roster is not told what it contains."
		)

	if not _records.has(key):
		return GSResult.success(null)

	_records.erase(key)

	var index := _order.find(key)
	if index >= 0:
		_order.remove_at(index)

	removed.emit(key, &"mirrored")
	return GSResult.success(null)


func clear() -> void:
	_records.clear()
	_order = PackedStringArray()


# --- Reporting --------------------------------------------------------------

func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()
	out.append("roster: %d players (%d connected, %d bots, %d alive)%s" % [
		count(), connected_count(), bot_count(), alive_count(),
		"" if authoritative else " [mirror]",
	])

	for record in records():
		out.append("  " + record.describe())

	return out


func describe() -> String:
	return "GSPlayerRoster(%d players%s)" % [
		count(), "" if authoritative else ", mirror"
	]


# --- Internals --------------------------------------------------------------

func _set_field(key: String, field: StringName, value: Variant) -> GSResult:
	if not authoritative:
		return _refuse_mirror(String(field))

	var record := get_record(key)

	if record == null:
		return GSResult.fail(GSError.CODE_INVALID, "No such player: '%s'." % key)

	# GSValue rather than ==: the incoming value comes from a console command, a wire
	# message or a menu, so its Variant type is not under this file's control, and == on
	# mismatched types is a runtime error that abandons the expression and leaves the
	# caller with an undefined condition.
	if GSValue.same(record.get(String(field)), value):
		return GSResult.success(record)

	record.set(String(field), value)
	changed.emit(key, field)
	return GSResult.success(record)


# hot-script: rules runs on an event: join, leave, team, class or character change, death, spawn. Per-tick work here: WRITE IT IN RUST.
func _refuse_mirror(what: String) -> GSResult:
	return GSResult.fail(
		GSError.CODE_FORBIDDEN,
		"A mirrored roster decides nothing; it is told. ('%s')" % what,
		"This instance has authoritative = false. The server's roster is the one that "
		+ "decides, and a client that can quietly assign itself to a team is a client "
		+ "that will."
	)


## Null when there is room, a [GSError] when there is not.
func _capacity_refusal(for_bot: bool) -> GSError:
	if for_bot and config.max_bots > 0 and bot_count() >= config.max_bots:
		return GSError.make(
			GSError.CODE_QUOTA,
			"There is room for %d bots and there are already that many." % config.max_bots
		)

	if config.max_players <= 0:
		return null

	var occupied := 0

	for record in records():
		if record.connected() or config.reserved_seats_count:
			occupied += 1

	if occupied < config.max_players:
		return null

	return GSError.make(
		GSError.CODE_QUOTA,
		"The session is full (%d of %d)." % [occupied, config.max_players],
		"Held seats count towards this by default: freeing a slot the moment a "
		+ "connection hiccups lets a stranger take the place of the player who is "
		+ "reconnecting into it."
	)
