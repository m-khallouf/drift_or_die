extends Node3D
class_name TrackGenerator

## Lays an endless road ahead of the car as it drives.
##
## The road is designed the way a race track is: as straights and corners.
## Corners come from a vocabulary of circuit features (hairpins, 90-degree
## corners, medium bends, sweepers, kinks, chicanes, esses and double-apex
## bends), each with its own angle and radius, and every corner eases in and out
## through clothoid (Euler spiral) transitions, so the curvature of the road
## changes continuously and never jumps. The road alternates between fast
## sections (long straights, sweepers, kinks) and technical sections (hairpins,
## chicanes, esses and tight corners on short straights).
##
## Which way each corner turns depends on where the road is heading compared
## with its general direction, which slowly wanders: the further the road has
## swung one way, the more likely the next corner turns it back. That mixes
## left and right turns naturally and keeps the road from spiralling, and every
## new stretch is checked against the road already laid so it never crosses or
## crowds itself. When the road has boxed itself in, the last stretches laid out
## (but not yet built) are taken back and laid again another way.
##
## Road is laid out generate_ahead in front of the car, built (meshes and
## collision) in chunks build_ahead in front of it, and removed keep_behind
## behind it, where a barrier closes the road off.

## Emitted when road is laid out or taken back, with the area (X and Z) it covers.
signal road_changed(bounds: Rect2)

@export var track_width: float = 14.0
@export var seed_value: int = 1337
## Pick a new seed every time generate() runs, so every run gets a new road.
## The seed in use is printed: turn this off and set seed_value to drive it again.
@export var randomize_seed: bool = true
@export var road_height: float = 0.08
@export var wall_height: float = 1.2

@export_group("Layout")
## The tightest radius any corner may have. Hairpins use it, and the radii of
## the other kinds of corner are multiples of it.
@export var min_corner_radius: float = 16.0
## Closest the centerlines of two parts of the road that are not neighbours may come.
@export var min_separation: float = 28.0
## Distance between centerline samples.
@export var sample_spacing: float = 3.0
## How far, in degrees, the road may swing away from its general direction.
## Past 90 it runs partly back the way it came, which hairpins need.
@export_range(60.0, 170.0) var max_heading_swing: float = 125.0
## The general direction wanders; beyond this distance from the origin it is
## steered back, so coordinates stay small however long the drive.
@export var home_radius: float = 1500.0

@export_group("Streaming")
## How far ahead of the car the road is laid out.
@export var generate_ahead: float = 700.0
## How far ahead of the car the road is built.
@export var build_ahead: float = 450.0
## How far behind the car built road is kept.
@export var keep_behind: float = 150.0
## Road samples in each built chunk.
@export var chunk_samples: int = 40

@export_group("Elevation")
## Height of the hills the road runs over, in meters above and below zero.
## 0 keeps the road flat.
@export var max_elevation: float = 6.0
## Steepest slope along the road, as rise over run.
@export var max_grade: float = 0.05

## Integration step for the curvature profile, in meters.
const MAX_STEP := 0.5
## Feature tries before the road takes back the stretch before.
const TRIES := 16
## Stretches taken back in a row, without the road getting any further, before
## it falls back to a plain bend.
const MAX_TAKE_BACKS := 12
## The kinds of section the road alternates between: how many features each
## has, the range of straight lengths in front of its features, and how often
## each kind of feature turns up in it.
const SECTIONS := {
	"fast": {
		"features": Vector2i(2, 4),
		"straight": Vector2(70.0, 260.0),
		"kinds": {"sweeper": 1.4, "kink": 1.0, "medium": 1.0, "double_apex": 0.5},
	},
	"technical": {
		"features": Vector2i(3, 5),
		"straight": Vector2(12.0, 70.0),
		"kinds": {"hairpin": 0.9, "tight": 1.6, "chicane": 1.0, "esses": 0.7, "medium": 0.8, "double_apex": 0.6},
	},
}

## Centerline and level tangents of the road that is built at the moment.
var centerline: PackedVector3Array = PackedVector3Array()
var tangents: PackedVector3Array = PackedVector3Array()
var half_width: float = 7.0
var start_transform: Transform3D = Transform3D.IDENTITY
## Road data is kept at least this far around the car so terrain built around
## it keeps matching the road. The terrain raises it to what it needs.
var history_radius: float = 600.0
## How many times no feature fitted and the road had to be pushed on anyway.
var forced_extensions: int = 0

var _rng := RandomNumberGenerator.new()
var _elevation := FastNoiseLite.new()

# Road samples still kept. Sample g lies g * sample_spacing along the road and
# is _samples[g - _base]; older ones have been dropped.
var _samples := PackedVector3Array()
var _base: int = 0
# Spatial hash of the kept samples for clearance checks: cell -> global indices.
var _grid: Dictionary = {}

# The end of the road laid so far: position, heading, length, and where along
# the road the next sample falls.
var _end: Dictionary = {"pos": Vector2.ZERO, "heading": 0.0, "arc": 0.0, "next": 0.0}
var _general_heading: float = 0.0
var _section: String = "fast"
var _section_left: int = 0
var _section_start: bool = true
var _section_kinds: Dictionary = {}
var _since_hairpin: int = 99
var _last_kind: String = ""
var _features_laid: int = 0
# The state before each feature still laid out but not built, newest last.
var _laid: Array = []
var _furthest: int = -1
var _take_backs: int = 0

var _chunks: Dictionary = {}
var _first_chunk: int = 0
var _next_chunk: int = 0
var _car_index: int = 0
var _tail_barrier: StaticBody3D
var _road_material: StandardMaterial3D
var _line_material: StandardMaterial3D
var _wall_material: StandardMaterial3D


## Lays out and builds the opening stretch of road. Call update() every frame
## after this to keep the road coming.
func generate() -> Dictionary:
	half_width = track_width * 0.5
	if randomize_seed:
		seed_value = randi() & 0x7fffffff
	_rng.seed = seed_value
	_elevation.seed = _rng.randi()
	_elevation.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_elevation.frequency = 1.0 / 420.0
	_elevation.fractal_type = FastNoiseLite.FRACTAL_FBM
	_elevation.fractal_octaves = 2
	_elevation.fractal_gain = 0.35

	_general_heading = _rng.randf() * TAU
	_end.heading = _general_heading
	_section = "fast"
	_section_left = SECTIONS.fast.features.y
	_road_material = _make_road_material()
	_line_material = _make_line_material()
	_wall_material = _make_wall_material()

	var start: int = ceili(30.0 / sample_spacing)
	_car_index = start
	_lay_road(-1)
	_build_chunks(-1)
	start_transform = _transform_at(start)
	_place_tail_barrier()
	print("Road seed %d" % seed_value)

	return {
		"centerline": centerline,
		"half_width": half_width,
		"start_transform": start_transform,
	}


## Lays out, builds and removes road around the car. A little work per call,
## so the frame rate holds.
func update(car_position: Vector3) -> void:
	_car_index = _nearest_index(car_position)
	_lay_road(2)
	_build_chunks(1)
	_free_chunks()
	_drop_history(Vector2(car_position.x, car_position.z))


## Height of the land the road runs over at (x, z).
func ground_height(x: float, z: float) -> float:
	return _elevation.get_noise_2d(x, z) * max_elevation


## Pieces of road centerline (as pairs of points) that touch [param area].
## The same pieces come back for any area while that road is kept.
func road_segments_in(area: Rect2) -> PackedVector3Array:
	var out := PackedVector3Array()
	var stride: int = 3
	var g: int = ceili(float(_base) / float(stride)) * stride
	var last: int = _last_index()
	while g + stride <= last:
		var a: Vector3 = _samples[g - _base]
		var b: Vector3 = _samples[g + stride - _base]
		var bounds := Rect2(Vector2(minf(a.x, b.x), minf(a.z, b.z)), Vector2(absf(a.x - b.x), absf(a.z - b.z)))
		if area.intersects(bounds, true):
			out.append(a)
			out.append(b)
		g += stride
	return out


# --- Laying out the road -----------------------------------------------------

func _last_index() -> int:
	return _base + _samples.size() - 1


## Adds features until the road reaches generate_ahead past the car.
## [param budget] limits how many (negative: no limit).
func _lay_road(budget: int) -> void:
	var target: int = _car_index + ceili(generate_ahead / sample_spacing)
	while _last_index() < target and budget != 0:
		_extend()
		budget -= 1


## Lays one feature, with the straight in front of it, onto the end of the road.
## If none fits, takes back the feature before it instead.
func _extend() -> void:
	var before: Dictionary = _snapshot()
	if _section_left <= 0:
		_section = "technical" if _section == "fast" else "fast"
		var counts: Vector2i = SECTIONS[_section].features
		_section_left = _rng.randi_range(counts.x, counts.y)
		_section_start = true
		_section_kinds.clear()

	var offset: float = wrapf(_end.heading - _general_heading, -PI, PI)
	for attempt in TRIES:
		var kind: String = _pick_kind(attempt, offset)
		var feature: Dictionary = _make_feature(kind)
		if kind == "hairpin":
			# Swing back across the general direction, no further than allowed.
			var room: float = absf(offset) + deg_to_rad(max_heading_swing - 5.0)
			if room < deg_to_rad(135.0):
				continue
			feature.corners[0].angle = minf(feature.corners[0].angle, room)
		var turns: PackedFloat32Array = _choose_turns(feature, offset)
		if turns.is_empty():
			continue
		var straight: float = _straight_length()
		if attempt * 2 >= TRIES:
			straight *= 0.5
		var pieces: Array = _feature_pieces(straight, feature, turns)
		var state: Dictionary = _end.duplicate()
		var points: PackedVector2Array = _trace(pieces, state)
		if _is_clear(points):
			_lay(points, state, kind, before)
			return
	# Nothing fits after this stretch: lay the stretch again another way.
	if _take_backs < MAX_TAKE_BACKS and _take_back():
		_take_backs += 1
		return
	_extend_fallback(offset, before)


func _pick_kind(attempt: int, offset: float) -> String:
	var kinds: Dictionary = SECTIONS[_section].kinds
	if _section == "technical" and attempt < 2:
		# A hairpin fits once the road has swung well off its general direction,
		# and brings it back across.
		if _since_hairpin >= 3 and absf(offset) > deg_to_rad(35.0) and _rng.randf() < 0.5:
			return "hairpin"
		# A technical section usually opens with a heavy braking zone at the
		# end of a long straight.
		if _section_start and _rng.randf() < 0.75:
			return "tight"
	var total: float = 0.0
	for kind in kinds:
		if _kind_allowed(kind):
			total += kinds[kind]
	var pick: float = _rng.randf() * total
	var chosen: String = "medium"
	for kind in kinds:
		if not _kind_allowed(kind):
			continue
		chosen = kind
		pick -= kinds[kind]
		if pick <= 0.0:
			break
	return chosen


func _kind_allowed(kind: String) -> bool:
	if kind == _last_kind and kind != "tight" and kind != "medium":
		return false
	if kind == "hairpin" and _since_hairpin < 3:
		return false
	if (kind == "esses" or kind == "chicane") and _section_kinds.has(kind):
		return false
	return true


## The straight in front of a feature: long in fast sections and short in
## technical ones, except that the first corner of a technical section comes at
## the end of a long straight. The road starts on a long straight.
func _straight_length() -> float:
	if _features_laid == 0:
		return _rng.randf_range(150.0, 220.0)
	var range_m: Vector2 = SECTIONS[_section].straight
	if _section == "technical" and _section_start:
		range_m = SECTIONS.fast.straight
	return _rng.randf_range(range_m.x, range_m.y)


## A feature is one or more corners with short links between them. Each corner
## has an unsigned angle and a radius, and "flip" when it turns the opposite way
## to the first corner of the feature.
func _make_feature(kind: String) -> Dictionary:
	var r: float = min_corner_radius
	var corners: Array = []
	var links: Array = []
	match kind:
		"hairpin":
			corners.append(_spec(_rng.randf_range(135.0, 180.0), _rng.randf_range(r, r * 1.5), false))
		"tight":
			corners.append(_spec(_rng.randf_range(70.0, 115.0), _rng.randf_range(r * 1.2, r * 2.4), false))
		"medium":
			corners.append(_spec(_rng.randf_range(35.0, 80.0), _rng.randf_range(r * 1.9, r * 3.7), false))
		"sweeper":
			corners.append(_spec(_rng.randf_range(50.0, 120.0), _rng.randf_range(r * 3.4, r * 6.2), false))
		"kink":
			corners.append(_spec(_rng.randf_range(10.0, 25.0), _rng.randf_range(r * 5.5, r * 11.0), false))
		"chicane":
			var angle: float = _rng.randf_range(30.0, 60.0)
			var radius: float = _rng.randf_range(r * 1.1, r * 2.0)
			corners.append(_spec(angle, radius, false))
			corners.append(_spec(angle * _rng.randf_range(0.8, 1.2), radius * _rng.randf_range(0.85, 1.2), true))
			links.append(_rng.randf_range(0.0, 10.0))
		"esses":
			for i in _rng.randi_range(3, 4):
				corners.append(_spec(_rng.randf_range(30.0, 65.0), _rng.randf_range(r * 1.75, r * 3.7), i % 2 == 1))
				if i > 0:
					links.append(_rng.randf_range(0.0, 25.0))
		"double_apex":
			corners.append(_spec(_rng.randf_range(40.0, 80.0), _rng.randf_range(r * 1.4, r * 2.8), false))
			corners.append(_spec(_rng.randf_range(35.0, 80.0), _rng.randf_range(r * 1.4, r * 2.8), false))
			links.append(_rng.randf_range(12.0, 40.0))
	return {"corners": corners, "links": links}


func _spec(angle_deg: float, radius: float, flip: bool) -> Dictionary:
	return {"angle": deg_to_rad(angle_deg), "radius": radius, "flip": flip}


## Picks which way the feature turns, given how far the road already points
## away from its general direction ([param offset], positive = to the right).
## Either way round is allowed if the road never swings past
## max_heading_swing; between two allowed ways, the one that leaves the road
## pointing closer to its general direction is the likelier. Returns the
## signed turn of each corner (positive = right), or nothing if neither way fits.
func _choose_turns(feature: Dictionary, offset: float) -> PackedFloat32Array:
	var limit: float = maxf(deg_to_rad(max_heading_swing), absf(offset))
	var options: Array = []
	var weights: Array = []
	for direction in [1.0, -1.0]:
		var turns := PackedFloat32Array()
		var heading: float = offset
		var fits: bool = true
		for corner in feature.corners:
			var turn: float = direction * (-corner.angle if corner.flip else corner.angle)
			turns.append(turn)
			heading += turn
			fits = fits and absf(heading) <= limit
		if fits:
			options.append(turns)
			weights.append(exp(-absf(heading) / deg_to_rad(45.0)))
	if options.is_empty():
		return PackedFloat32Array()
	if options.size() == 2 and _rng.randf() * (weights[0] + weights[1]) > weights[0]:
		return options[1]
	return options[0]


func _feature_pieces(straight: float, feature: Dictionary, turns: PackedFloat32Array) -> Array:
	var pieces: Array = [[straight, 0.0, 0.0]]
	for i in turns.size():
		if i > 0:
			pieces.append([feature.links[i - 1], 0.0, 0.0])
		pieces.append_array(_corner_pieces(turns[i], feature.corners[i].radius))
	return pieces


## A corner turning through [param turn] radians (positive = right) at
## [param radius], entered and left through clothoids so the curvature ramps
## up from zero and back down instead of jumping. Pieces are
## [length, curvature at start, curvature at end].
func _corner_pieces(turn: float, radius: float) -> Array:
	var angle: float = absf(turn)
	var curvature: float = signf(turn) / radius
	var spiral: float = minf(clampf(radius * 0.55, 6.0, 30.0), angle * radius * 0.5)
	var arc: float = angle * radius - spiral
	return [
		[spiral, 0.0, curvature],
		[arc, curvature, curvature],
		[spiral, curvature, 0.0],
	]


## When no feature fits, the road bends gently back toward its general
## direction, trying smaller bends on shorter straights.
func _extend_fallback(offset: float, before: Dictionary) -> void:
	var points := PackedVector2Array()
	var state: Dictionary = {}
	for attempt in 6:
		var turn: float = clampf(-offset, -deg_to_rad(70.0), deg_to_rad(70.0)) * (1.0 - attempt * 0.15)
		if absf(turn) < deg_to_rad(5.0):
			turn = deg_to_rad(20.0) * (1.0 if attempt % 2 == 0 else -1.0)
		var pieces: Array = [[maxf(30.0 - attempt * 5.0, 6.0), 0.0, 0.0]]
		pieces.append_array(_corner_pieces(turn, min_corner_radius * 3.0))
		state = _end.duplicate()
		points = _trace(pieces, state)
		if _is_clear(points):
			_lay(points, state, "medium", before)
			return
	forced_extensions += 1
	push_warning("TrackGenerator: no clear way on for the road, laying it anyway.")
	_lay(points, state, "medium", before)


func _lay(points: PackedVector2Array, state: Dictionary, kind: String, before: Dictionary) -> void:
	_laid.append(before)
	if _laid.size() > 8:
		_laid.pop_front()
	_commit(points, state)
	_after_feature(kind)
	if _last_index() > _furthest:
		_furthest = _last_index()
		_take_backs = 0


## Takes back the last feature laid, if the road built so far does not use it.
func _take_back() -> bool:
	if _laid.is_empty():
		return false
	var before: Dictionary = _laid.back()
	if before.first <= _next_chunk * chunk_samples + 1:
		return false
	_laid.pop_back()
	var lo := Vector2(INF, INF)
	var hi := Vector2(-INF, -INF)
	while _last_index() >= before.first:
		var p: Vector3 = _samples[_samples.size() - 1]
		var flat := Vector2(p.x, p.z)
		var key: Vector2i = _cell(flat)
		var bucket: Array = _grid[key]
		bucket.pop_back()
		if bucket.is_empty():
			_grid.erase(key)
		lo = lo.min(flat)
		hi = hi.max(flat)
		_samples.resize(_samples.size() - 1)
	_restore(before)
	road_changed.emit(Rect2(lo, hi - lo))
	return true


func _snapshot() -> Dictionary:
	return {
		"first": _last_index() + 1,
		"end": _end.duplicate(),
		"general_heading": _general_heading,
		"section": _section,
		"section_left": _section_left,
		"section_start": _section_start,
		"section_kinds": _section_kinds.duplicate(),
		"since_hairpin": _since_hairpin,
		"last_kind": _last_kind,
		"features_laid": _features_laid,
	}


func _restore(before: Dictionary) -> void:
	_end = before.end.duplicate()
	_general_heading = before.general_heading
	_section = before.section
	_section_left = before.section_left
	_section_start = before.section_start
	_section_kinds = before.section_kinds.duplicate()
	_since_hairpin = before.since_hairpin
	_last_kind = before.last_kind
	_features_laid = before.features_laid


func _after_feature(kind: String) -> void:
	_features_laid += 1
	_section_left -= 1
	_section_start = false
	_section_kinds[kind] = true
	_last_kind = kind
	_since_hairpin = 0 if kind == "hairpin" else _since_hairpin + 1

	# Let the general direction wander, and turn it home when far out.
	_general_heading += _rng.randf_range(-1.0, 1.0) * deg_to_rad(12.0)
	var distance: float = (_end.pos as Vector2).length()
	if distance > home_radius:
		var home: float = (-(_end.pos as Vector2)).angle()
		var pull: float = deg_to_rad(20.0) * clampf((distance - home_radius) / (home_radius * 0.5), 0.0, 1.0)
		_general_heading += clampf(wrapf(home - _general_heading, -PI, PI), -pull, pull)


## Samples pieces laid on from [param state] (the end of the road), every
## sample_spacing along the road, and moves [param state] to their end.
func _trace(pieces: Array, state: Dictionary) -> PackedVector2Array:
	var out := PackedVector2Array()
	var pos: Vector2 = state.pos
	var heading: float = state.heading
	var arc: float = state.arc
	var next_sample: float = state.next
	for piece in pieces:
		var length: float = piece[0]
		if length <= 0.0:
			continue
		var k0: float = piece[1]
		var dk: float = (float(piece[2]) - k0) / length
		var subs: int = maxi(1, ceili(length / MAX_STEP))
		var h: float = length / float(subs)
		for j in subs:
			var s: float = (float(j) + 0.5) * h
			var theta: float = heading + k0 * s + 0.5 * dk * s * s
			var next_pos: Vector2 = pos + Vector2(cos(theta), sin(theta)) * h
			var next_arc: float = arc + h
			while next_sample <= next_arc:
				out.append(pos.lerp(next_pos, (next_sample - arc) / h))
				next_sample += sample_spacing
			pos = next_pos
			arc = next_arc
		heading += 0.5 * (k0 + float(piece[2])) * length
	state.pos = pos
	state.heading = heading
	state.arc = arc
	state.next = next_sample
	return out


## True if the new points keep min_separation from all kept road and from each
## other. Points less than about a quarter turn apart along the road cannot be
## that close on a road no tighter than min_corner_radius, so they are skipped;
## this lets hairpins through while catching every crossing.
func _is_clear(points: PackedVector2Array) -> bool:
	var window: int = ceili(minf(PI * min_separation * 0.5, PI * min_corner_radius) / sample_spacing)
	var limit: float = min_separation * min_separation
	var first: int = _last_index() + 1
	for j in points.size():
		var p: Vector2 = points[j]
		var g: int = first + j
		var key: Vector2i = _cell(p)
		for dx in range(-1, 2):
			for dy in range(-1, 2):
				var bucket: Variant = _grid.get(key + Vector2i(dx, dy))
				if bucket == null:
					continue
				for k in bucket:
					if g - k >= window:
						var q: Vector3 = _samples[k - _base]
						if p.distance_squared_to(Vector2(q.x, q.z)) < limit:
							return false
		for i in range(0, j - window + 1):
			if p.distance_squared_to(points[i]) < limit:
				return false
	return true


func _cell(p: Vector2) -> Vector2i:
	return Vector2i(floori(p.x / min_separation), floori(p.y / min_separation))


## Adds the points to the road. Heights follow the land, limited to max_grade.
func _commit(points: PackedVector2Array, state: Dictionary) -> void:
	var climb: float = max_grade * sample_spacing
	var lo := Vector2(INF, INF)
	var hi := Vector2(-INF, -INF)
	for p in points:
		var height: float = ground_height(p.x, p.y)
		if not _samples.is_empty():
			var previous: float = _samples[_samples.size() - 1].y
			height = clampf(height, previous - climb, previous + climb)
		var g: int = _base + _samples.size()
		_samples.append(Vector3(p.x, height, p.y))
		var key: Vector2i = _cell(p)
		if _grid.has(key):
			_grid[key].append(g)
		else:
			_grid[key] = [g]
		lo = lo.min(p)
		hi = hi.max(p)
	_end = state
	if not points.is_empty():
		road_changed.emit(Rect2(lo, hi - lo))


## Drops the oldest samples once they are behind the built road and further
## than history_radius from the car.
func _drop_history(car: Vector2) -> void:
	var keep_from: int = _first_chunk * chunk_samples
	var limit: float = history_radius * history_radius
	var count: int = 0
	while _base + count < keep_from:
		var p: Vector3 = _samples[count]
		if Vector2(p.x, p.z).distance_squared_to(car) < limit:
			break
		count += 1
	if count == 0:
		return
	for i in count:
		var p: Vector3 = _samples[i]
		var key: Vector2i = _cell(Vector2(p.x, p.z))
		var bucket: Array = _grid[key]
		bucket.pop_front()
		if bucket.is_empty():
			_grid.erase(key)
	_samples = _samples.slice(count)
	_base += count


# --- Building the road -------------------------------------------------------

## Builds the chunks that come within build_ahead of the car.
## [param budget] limits how many (negative: no limit).
func _build_chunks(budget: int) -> void:
	var limit: int = _car_index + ceili(build_ahead / sample_spacing)
	var built: bool = false
	while budget != 0:
		var last: int = (_next_chunk + 1) * chunk_samples
		if last > limit or last + 1 > _last_index():
			break
		_build_chunk(_next_chunk)
		_next_chunk += 1
		budget -= 1
		built = true
	if built:
		_update_built_road()


## Removes chunks once they are keep_behind behind the car.
func _free_chunks() -> void:
	var behind: int = _car_index - ceili(keep_behind / sample_spacing)
	var freed: bool = false
	while _first_chunk < _next_chunk - 1 and (_first_chunk + 1) * chunk_samples < behind:
		_chunks[_first_chunk].queue_free()
		_chunks.erase(_first_chunk)
		_first_chunk += 1
		freed = true
	if freed:
		_update_built_road()
		_place_tail_barrier()


func _update_built_road() -> void:
	centerline = PackedVector3Array()
	tangents = PackedVector3Array()
	if _next_chunk <= _first_chunk:
		return
	for g in range(_first_chunk * chunk_samples, _next_chunk * chunk_samples + 1):
		centerline.append(_samples[g - _base])
		tangents.append(_tangent(g))


## Nearest built sample to [param position], searched near the last one first.
func _nearest_index(position_3d: Vector3) -> int:
	var lo: int = maxi(_first_chunk * chunk_samples, _base)
	var hi: int = mini(_next_chunk * chunk_samples, _last_index())
	if hi < lo:
		return _car_index
	var target := Vector2(position_3d.x, position_3d.z)
	var best: int = clampi(_car_index, lo, hi)
	var best_distance: float = INF
	for g in range(clampi(_car_index - 40, lo, hi), clampi(_car_index + 40, lo, hi) + 1):
		var p: Vector3 = _samples[g - _base]
		var d: float = target.distance_squared_to(Vector2(p.x, p.z))
		if d < best_distance:
			best_distance = d
			best = g
	if best_distance > 400.0:
		for g in range(lo, hi + 1):
			var p: Vector3 = _samples[g - _base]
			var d: float = target.distance_squared_to(Vector2(p.x, p.z))
			if d < best_distance:
				best_distance = d
				best = g
	return best


## Level direction of the road at sample [param g]. The car stays upright (its
## pitch and roll are locked), and respawns are pointed along these.
func _tangent(g: int) -> Vector3:
	var prev: Vector3 = _samples[maxi(g - 1, _base) - _base]
	var next: Vector3 = _samples[mini(g + 1, _last_index()) - _base]
	var direction: Vector3 = next - prev
	direction.y = 0.0
	return direction.normalized()


func _transform_at(g: int) -> Transform3D:
	var spawn: Vector3 = _samples[g - _base] + Vector3.UP * 1.25
	return Transform3D(Basis.IDENTITY, spawn).looking_at(spawn + _tangent(g), Vector3.UP)


func _build_chunk(index: int) -> void:
	var points := PackedVector3Array()
	var sides := PackedVector3Array()
	for g in range(index * chunk_samples, (index + 1) * chunk_samples + 1):
		points.append(_samples[g - _base])
		sides.append(_tangent(g).cross(Vector3.UP).normalized())

	var chunk := Node3D.new()
	chunk.name = "Chunk%d" % index

	var road_mesh: ArrayMesh = _add_ribbon_to_mesh(ArrayMesh.new(), points, sides, half_width, -half_width, road_height)
	road_mesh.surface_set_material(0, _road_material)
	var road := MeshInstance3D.new()
	road.name = "Road"
	road.mesh = road_mesh
	chunk.add_child(road)
	var road_body := StaticBody3D.new()
	road_body.name = "TrackBody"
	var road_shape := CollisionShape3D.new()
	road_shape.name = "TrackShape"
	road_shape.shape = road_mesh.create_trimesh_shape()
	road_body.add_child(road_shape)
	chunk.add_child(road_body)

	var line_mesh: ArrayMesh = _add_ribbon_to_mesh(
		ArrayMesh.new(), points, sides, half_width - 0.15, half_width - 0.55, road_height + 0.02
	)
	line_mesh = _add_ribbon_to_mesh(
		line_mesh, points, sides, -half_width + 0.55, -half_width + 0.15, road_height + 0.02
	)
	for surface in line_mesh.get_surface_count():
		line_mesh.surface_set_material(surface, _line_material)
	var lines := MeshInstance3D.new()
	lines.name = "EdgeLines"
	lines.mesh = line_mesh
	chunk.add_child(lines)

	for side_offset in [half_width, -half_width]:
		var wall_mesh: ArrayMesh = _build_wall_mesh(points, sides, side_offset)
		wall_mesh.surface_set_material(0, _wall_material)
		var wall := MeshInstance3D.new()
		wall.name = "WallMesh"
		wall.mesh = wall_mesh
		chunk.add_child(wall)
		var body := StaticBody3D.new()
		body.name = "WallBody"
		body.add_to_group("wall")
		var shape := CollisionShape3D.new()
		var trimesh: ConcavePolygonShape3D = wall_mesh.create_trimesh_shape()
		trimesh.backface_collision = true
		shape.shape = trimesh
		body.add_child(shape)
		chunk.add_child(body)

	add_child(chunk)
	_chunks[index] = chunk


## A wall across the road where the built road starts, so the car cannot drive
## off the end of it.
func _place_tail_barrier() -> void:
	if _tail_barrier == null:
		_tail_barrier = StaticBody3D.new()
		_tail_barrier.name = "TailBarrier"
		_tail_barrier.add_to_group("wall")
		var box := BoxMesh.new()
		box.size = Vector3(track_width, wall_height, 0.6)
		box.material = _wall_material
		var mesh := MeshInstance3D.new()
		mesh.mesh = box
		_tail_barrier.add_child(mesh)
		var shape := CollisionShape3D.new()
		var box_shape := BoxShape3D.new()
		box_shape.size = Vector3(track_width, wall_height, 0.6)
		shape.shape = box_shape
		_tail_barrier.add_child(shape)
		add_child(_tail_barrier)
	var g: int = _first_chunk * chunk_samples
	var at: Vector3 = _samples[g - _base] + Vector3.UP * (road_height + wall_height * 0.5)
	_tail_barrier.transform = Transform3D(Basis.IDENTITY, at).looking_at(at + _tangent(g), Vector3.UP)


func _add_ribbon_to_mesh(
	mesh: ArrayMesh,
	points: PackedVector3Array,
	sides: PackedVector3Array,
	offset_a: float,
	offset_b: float,
	y: float
) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var n: int = points.size()

	for i in n:
		st.add_vertex(points[i] + sides[i] * offset_a + Vector3.UP * y)
		st.add_vertex(points[i] + sides[i] * offset_b + Vector3.UP * y)

	for i in n - 1:
		var a: int = i * 2
		var b: int = a + 1
		var c: int = a + 2
		var d: int = a + 3
		st.add_index(a)
		st.add_index(b)
		st.add_index(c)
		st.add_index(b)
		st.add_index(d)
		st.add_index(c)

	st.generate_normals()
	st.commit(mesh)
	return mesh


func _build_wall_mesh(points: PackedVector3Array, sides: PackedVector3Array, offset: float) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var n: int = points.size()

	for i in n:
		var base: Vector3 = points[i] + sides[i] * offset
		st.add_vertex(base + Vector3.UP * road_height)
		st.add_vertex(base + Vector3.UP * (road_height + wall_height))

	for i in n - 1:
		var a: int = i * 2
		var b: int = a + 1
		var c: int = a + 2
		var d: int = a + 3
		st.add_index(a)
		st.add_index(b)
		st.add_index(c)
		st.add_index(b)
		st.add_index(d)
		st.add_index(c)

	st.generate_normals()
	return st.commit()


func _make_wall_material() -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.85, 0.2, 0.15)
	mat.roughness = 0.8
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	return mat


func _make_road_material() -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.08, 0.08, 0.09)
	mat.roughness = 0.9
	mat.metallic = 0.0
	return mat


func _make_line_material() -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.95, 0.95, 0.9)
	mat.roughness = 0.6
	mat.emission_enabled = true
	mat.emission = Color(0.6, 0.6, 0.55)
	mat.emission_energy_multiplier = 0.4
	return mat
