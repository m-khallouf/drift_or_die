extends Node3D
class_name TerrainGenerator

## Streams a Perlin-noise landscape around the car in square tiles.
## The ground is flattened under and next to the road, at the road's own
## height, then blends smoothly into the surrounding hills, which rise and fall
## with the land the road runs over. Tiles are built as the car comes near,
## rebuilt when road next to them is laid out or taken back, and freed once
## the car has left them behind. Distance fog hides the edge of the streamed area.

@export var tile_size: float = 64.0
@export var tile_cells: int = 20
## Tiles are kept around the car out to this distance.
@export var view_radius: float = 380.0
@export var noise_seed: int = 42
@export var noise_frequency: float = 0.006
@export var noise_amplitude: float = 20.0
@export var shoulder_width: float = 10.0
@export var blend_width: float = 22.0
@export var base_height: float = -0.05
## Tiles built or rebuilt per frame while driving.
@export var tiles_per_frame: int = 1
## Fade the landscape into the sky before the edge of the streamed area.
@export var hide_edge_with_fog: bool = true

## Road further than this from a point does not shape the ground there. It is
## past the end of the blend into the hills, where the road no longer shows.
const ROAD_REACH := 45.0

var _noise := FastNoiseLite.new()
var _track: TrackGenerator
var _tiles: Dictionary = {}
var _dirty: Dictionary = {}
var _material: StandardMaterial3D
var _flat_radius: float = 0.0
var _blend_end: float = 0.0


## Builds the landscape around [param center] and keeps it in step with the
## road [param track] lays. Call update() every frame after this.
func generate(track: TrackGenerator, center: Vector3) -> void:
	_noise.seed = noise_seed
	_noise.noise_type = FastNoiseLite.TYPE_PERLIN
	_noise.frequency = noise_frequency
	_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	_noise.fractal_octaves = 4
	_noise.fractal_lacunarity = 2.0
	_noise.fractal_gain = 0.5

	_flat_radius = track.half_width + shoulder_width
	_blend_end = _flat_radius + blend_width
	_material = StandardMaterial3D.new()
	_material.vertex_color_use_as_albedo = true
	_material.roughness = 1.0
	_material.metallic = 0.0

	_track = track
	# The road must remember every stretch that shaped a tile still standing.
	track.history_radius = maxf(track.history_radius, view_radius + tile_size * 2.5 + ROAD_REACH)
	track.road_changed.connect(_on_road_changed)
	if hide_edge_with_fog:
		_setup_fog()
	_stream(center, -1)


## Builds, rebuilds and frees tiles around [param center], a few per call.
func update(center: Vector3) -> void:
	_stream(center, tiles_per_frame)


func _stream(center: Vector3, budget: int) -> void:
	var here := Vector2(center.x, center.z)
	for key in _tiles.keys():
		if _tile_center(key).distance_to(here) > view_radius + tile_size:
			_tiles[key].queue_free()
			_tiles.erase(key)
			_dirty.erase(key)

	# Tiles to (re)build, nearest first.
	var wanted: Array = []
	var reach: int = ceili(view_radius / tile_size)
	var middle := Vector2i(floori(here.x / tile_size), floori(here.y / tile_size))
	for dz in range(-reach, reach + 1):
		for dx in range(-reach, reach + 1):
			var key: Vector2i = middle + Vector2i(dx, dz)
			var distance: float = _tile_center(key).distance_to(here)
			if distance <= view_radius and (not _tiles.has(key) or _dirty.has(key)):
				wanted.append([distance, key])
	wanted.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])

	for item in wanted:
		if budget == 0:
			break
		_build_tile(item[1])
		budget -= 1


func _tile_center(key: Vector2i) -> Vector2:
	return (Vector2(key) + Vector2(0.5, 0.5)) * tile_size


func _on_road_changed(bounds: Rect2) -> void:
	var area: Rect2 = bounds.grow(ROAD_REACH + 10.0)
	for key in _tiles:
		if Rect2(Vector2(key) * tile_size, Vector2(tile_size, tile_size)).intersects(area):
			_dirty[key] = true


func _build_tile(key: Vector2i) -> void:
	var origin: Vector2 = Vector2(key) * tile_size
	var cells: int = maxi(tile_cells, 2)
	var spacing: float = tile_size / float(cells)
	var road: Dictionary = _prepare_segments(
		_track.road_segments_in(Rect2(origin, Vector2(tile_size, tile_size)).grow(ROAD_REACH + spacing))
	)

	# Heights with a one-cell border, so normals match across tile edges.
	var row: int = cells + 3
	var heights := PackedFloat32Array()
	var hills := PackedFloat32Array()
	heights.resize(row * row)
	hills.resize(row * row)
	for z in row:
		var world_z: float = origin.y + float(z - 1) * spacing
		var nearby: PackedInt32Array = _segments_near_row(road, world_z)
		for x in row:
			var sample: Vector2 = _height_at(origin.x + float(x - 1) * spacing, world_z, road, nearby)
			heights[z * row + x] = sample.x
			hills[z * row + x] = sample.y

	var verts_per_row: int = cells + 1
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var uvs := PackedVector2Array()
	var collision_heights := PackedFloat32Array()
	for z in verts_per_row:
		for x in verts_per_row:
			var i: int = (z + 1) * row + (x + 1)
			vertices.append(Vector3(origin.x + float(x) * spacing, heights[i], origin.y + float(z) * spacing))
			normals.append(Vector3(
				heights[i - 1] - heights[i + 1], 2.0 * spacing, heights[i - row] - heights[i + row]
			).normalized())
			colors.append(_color_for(hills[i]))
			uvs.append(Vector2(float(x) / float(cells), float(z) / float(cells)))
			collision_heights.append(heights[i] / spacing)

	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_COLOR] = colors
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = _tile_indices(cells)
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, _material)

	if _tiles.has(key):
		_tiles[key].queue_free()
	var tile := Node3D.new()
	tile.name = "Tile_%d_%d" % [key.x, key.y]
	var instance := MeshInstance3D.new()
	instance.name = "TerrainMesh"
	instance.mesh = mesh
	tile.add_child(instance)

	# A height map is much cheaper to set up than a triangle mesh. Its points
	# are one unit apart, so it holds heights in cell units and is scaled up.
	var shape := HeightMapShape3D.new()
	shape.map_width = verts_per_row
	shape.map_depth = verts_per_row
	shape.map_data = collision_heights
	var body := StaticBody3D.new()
	body.name = "TerrainBody"
	var collision := CollisionShape3D.new()
	collision.name = "TerrainShape"
	collision.shape = shape
	collision.transform = Transform3D(
		Basis.IDENTITY.scaled(Vector3.ONE * spacing),
		Vector3(origin.x + tile_size * 0.5, 0.0, origin.y + tile_size * 0.5)
	)
	body.add_child(collision)
	tile.add_child(body)
	add_child(tile)
	_tiles[key] = tile
	_dirty.erase(key)


var _indices: PackedInt32Array
var _indices_cells: int = -1


## Triangle indices for a tile, the same for every tile.
func _tile_indices(cells: int) -> PackedInt32Array:
	if _indices_cells == cells:
		return _indices
	_indices = PackedInt32Array()
	var verts_per_row: int = cells + 1
	for z in cells:
		for x in cells:
			var i: int = z * verts_per_row + x
			var right: int = i + 1
			var down: int = i + verts_per_row
			var down_right: int = down + 1
			_indices.append_array([i, right, down, right, down_right, down])
	_indices_cells = cells
	return _indices


## Road segments split into flat arrays, with the area each one can shape.
func _prepare_segments(segments: PackedVector3Array) -> Dictionary:
	var road: Dictionary = {}
	for field in ["ax", "az", "ay", "dx", "dz", "dy", "inv", "min_x", "max_x", "min_z", "max_z"]:
		road[field] = PackedFloat32Array()
	for s in range(0, segments.size(), 2):
		var a: Vector3 = segments[s]
		var b: Vector3 = segments[s + 1]
		road.ax.append(a.x)
		road.az.append(a.z)
		road.ay.append(a.y)
		road.dx.append(b.x - a.x)
		road.dz.append(b.z - a.z)
		road.dy.append(b.y - a.y)
		road.inv.append(1.0 / maxf((b.x - a.x) * (b.x - a.x) + (b.z - a.z) * (b.z - a.z), 1e-6))
		road.min_x.append(minf(a.x, b.x) - ROAD_REACH)
		road.max_x.append(maxf(a.x, b.x) + ROAD_REACH)
		road.min_z.append(minf(a.z, b.z) - ROAD_REACH)
		road.max_z.append(maxf(a.z, b.z) + ROAD_REACH)
	return road


## Segments that can reach a point on the row at [param world_z].
func _segments_near_row(road: Dictionary, world_z: float) -> PackedInt32Array:
	var nearby := PackedInt32Array()
	var min_z: PackedFloat32Array = road.min_z
	var max_z: PackedFloat32Array = road.max_z
	for s in min_z.size():
		if min_z[s] <= world_z and world_z <= max_z[s]:
			nearby.append(s)
	return nearby


## Ground height at (x, z), and how much of it is hills (for the colour).
##
## Next to the road the ground is at the road's height: an inverse-distance
## blend of the nearby road, which follows the nearest stretch closely and
## joins stretches at different heights with a gentle slope. It fades into the
## land the road runs over, and the hills rise out of that further away. Only
## road within ROAD_REACH counts, with weights that fade to zero there, so the
## ground at a point is the same whichever tile works it out.
func _height_at(x: float, z: float, road: Dictionary, nearby: PackedInt32Array) -> Vector2:
	var closest: float = INF
	var weight_sum: float = 0.0
	var height_sum: float = 0.0
	var reach_squared: float = ROAD_REACH * ROAD_REACH
	var min_x: PackedFloat32Array = road.min_x
	var max_x: PackedFloat32Array = road.max_x
	var ax: PackedFloat32Array = road.ax
	var az: PackedFloat32Array = road.az
	var dx: PackedFloat32Array = road.dx
	var dz: PackedFloat32Array = road.dz
	var inv: PackedFloat32Array = road.inv
	var ay: PackedFloat32Array = road.ay
	var dy: PackedFloat32Array = road.dy
	for s in nearby:
		if x < min_x[s] or x > max_x[s]:
			continue
		var px: float = x - ax[s]
		var pz: float = z - az[s]
		var t: float = clampf((px * dx[s] + pz * dz[s]) * inv[s], 0.0, 1.0)
		var ex: float = px - dx[s] * t
		var ez: float = pz - dz[s] * t
		var d2: float = ex * ex + ez * ez
		if d2 < closest:
			closest = d2
		if d2 < reach_squared:
			var fade: float = 1.0 - d2 / reach_squared
			var w: float = fade * fade / ((d2 + 4.0) * (d2 + 4.0))
			weight_sum += w
			height_sum += w * (ay[s] + dy[s] * t)

	var land: float = _track.ground_height(x, z)
	var blend: float = smoothstep(_flat_radius, _blend_end, sqrt(closest))
	var ground: float = land
	if weight_sum > 0.0:
		ground = lerpf(height_sum / weight_sum, land, blend)
	var noise_value: float = _noise.get_noise_2d(x, z) * 0.5 + 0.5
	var hill: float = clampf(noise_value, 0.0, 1.0) * noise_amplitude * blend
	return Vector2(ground + base_height + hill, hill)


## Depth fog in the sky's horizon colour that is fully opaque before the edge
## of the streamed tiles.
func _setup_fog() -> void:
	var environment: Environment = get_world_3d().environment if is_inside_tree() else null
	if environment == null:
		return
	var horizon := Color(0.62, 0.72, 0.85)
	if environment.sky != null and environment.sky.sky_material is ProceduralSkyMaterial:
		horizon = (environment.sky.sky_material as ProceduralSkyMaterial).sky_horizon_color
	var edge: float = view_radius - tile_size * 0.75
	environment.fog_enabled = true
	environment.fog_mode = Environment.FOG_MODE_DEPTH
	environment.fog_light_color = horizon
	environment.fog_density = 1.0
	environment.fog_sky_affect = 0.0
	environment.fog_depth_begin = edge * 0.4
	environment.fog_depth_end = edge
	environment.fog_depth_curve = 1.0


func _color_for(height: float) -> Color:
	var t: float = clampf(height / maxf(noise_amplitude, 0.001), 0.0, 1.0)
	var grass := Color(0.24, 0.42, 0.18)
	var rock := Color(0.42, 0.38, 0.32)
	return grass.lerp(rock, t * t)
