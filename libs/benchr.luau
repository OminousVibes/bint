--!strict
--!optimize 2

--# ARRAY UTILS

local function insert_sorted(arr: { number }, value: number)
	local left, right = 1, #arr
	while left <= right do
		local mid = math.floor((left + right) / 2)
		if arr[mid] < value then
			left = mid + 1
		else
			right = mid - 1
		end
	end
	table.insert(arr, left, value)
end

local function create_number_matrix(rows: number, cols: number, value: number): { { number } }
	local matrix = table.create(rows) :: { { number } }
	for i = 1, rows do
		matrix[i] = table.create(cols, value)
	end
	return matrix
end

local function create_stats_matrix(rows: number, cols: number): { { { number } } }
	local matrix = table.create(rows) :: { { { number } } }
	for i = 1, rows do
		local row = table.create(cols) :: { { number } }
		for j = 1, cols do
			row[j] = {}
		end
		matrix[i] = row
	end
	return matrix
end

--# UTILS

local function clamp_int(value: number, min_value: number, max_value: number): number
	local rounded = math.floor(value + 0.5)
	if rounded < min_value then
		return min_value
	end
	if rounded > max_value then
		return max_value
	end
	return rounded
end

local function noop_run(...: any): ...any
	return
end

local function percentile_index(sample_count: number, percentile: number): number
	local index = math.ceil((percentile / 100) * sample_count)
	if index < 1 then
		return 1
	end
	if index > sample_count then
		return sample_count
	end
	return index
end

-- local deterministic PRNG so benchmark shuffling does not perturb math.random state
local LCG_MOD = 2_147_483_647
local LCG_MULTIPLIER = 48_271

local function lcg_next(seed: number): number
	local next_seed = (seed * LCG_MULTIPLIER) % LCG_MOD
	if next_seed <= 0 then
		return 1
	end
	return next_seed
end

local function shuffle_in_place(values: { number }, seed: number): number
	for i = #values, 2, -1 do
		seed = lcg_next(seed)
		local j = (seed % i) + 1
		values[i], values[j] = values[j], values[i]
	end
	return seed
end

--# TYPES

export type BenchmarkSetup = (number) -> ...any
export type BenchmarkRun = (...any) -> ...any
export type BenchmarkInterleaveMode = "chunk"

export type BenchmarkProfileConfig = {
	name: string,
	setup: BenchmarkSetup,
	run: BenchmarkRun,
	arg_count: number?,
	subtract_baseline: boolean?,
}

type BenchmarkProfile = {
	name: string,
	setup: BenchmarkSetup,
	run: BenchmarkRun,
	arg_count: number,
	subtract_baseline: boolean,
}

export type BenchmarkConfig = {
	title: string,
	n_values: { number },
	profiles: { BenchmarkProfileConfig },
	randomize_n_order: boolean?,
	interleave_mode: BenchmarkInterleaveMode?,
}

export type BenchmarkPrepareOptions = {
	preset: ("fast" | "normal" | "thorough")?,
	target_seconds: number?,
	calibration_seconds: number?,
	warmup_seconds: number?,
	jit_warmup_runs: number?,
	baseline_k: number?,
}

export type Benchmark = {
	_title: string,
	_n_values: { number },
	_profiles: { BenchmarkProfile },
	_profile_index_by_name: { [string]: number },
	_randomize_n_order: boolean,
	_interleave_mode: BenchmarkInterleaveMode,
	_stats: { { { number } } },
	_dummy_sink: { any },
	_prepared: boolean,
	_adaptive_iterations: { { number } },
	_baseline_per_iteration: { { number } },
	_wall_per_iteration: { { number } },
	_chunk_size_per_n: { { number } },
	_target_seconds: number,
	_calibration_seconds: number,
	_sample_wall_seconds: number,
	_min_iterations: number,
	_max_iterations: number,
	_warmup_seconds: number,
	_jit_warmup_runs: number,
	_baseline_interval_k: number,
	_shuffle_seed: number,
	_warmup_sink: number?,

	reset: (self: Benchmark) -> (),
	get_profile_names: (self: Benchmark) -> { string },
	get_percentile: (self: Benchmark, profile_name: string, n_index: number, percentile: number) -> number,
	get_percentiles: (self: Benchmark, profile_name: string, percentile: number) -> { number },
	get_samples: (self: Benchmark, profile_name: string, n_index: number?) -> { number },
	prepare: (self: Benchmark, options: BenchmarkPrepareOptions?) -> (),
	run: (self: Benchmark, iterations: number?) -> (),

	_resolve_profile_index: (self: Benchmark, profile_name: string) -> number,
	_record_result: (self: Benchmark, profile_index: number, n_index: number, value: number) -> (),
	_prepare_args_for_n: (self: Benchmark, profile: BenchmarkProfile, n: number, iterations: number) -> { { any } },
	_measure_batch: (
		self: Benchmark,
		all_args: { { any } },
		iterations: number,
		arg_count: number,
		fn: BenchmarkRun
	) -> number,
}

--# BENCHMARK

local Benchmark = {}
Benchmark.__index = Benchmark

function Benchmark.new(config: BenchmarkConfig): Benchmark
	if type(config) ~= "table" then
		error("Benchmark.new requires a configuration table", 2)
	end

	local title = config.title
	if type(title) ~= "string" or #title == 0 then
		error("Benchmark configuration requires a non-empty 'title' string", 2)
	end

	local n_values = config.n_values
	if type(n_values) ~= "table" or #n_values == 0 then
		error(string.format("Benchmark '%s' requires an 'n_values' array with at least one number", title), 2)
	end
	for i = 1, #n_values do
		local n = n_values[i]
		if type(n) ~= "number" or n ~= n then
			error(string.format("Benchmark '%s' has an invalid N value at index %d", title, i), 2)
		end
		if i > 1 and n <= n_values[i - 1] then
			error(
				string.format(
					"Benchmark '%s' N values must be strictly ascending with no duplicates (index %d: %s <= %s)",
					title,
					i,
					tostring(n),
					tostring(n_values[i - 1])
				),
				2
			)
		end
	end

	local randomize_n_order = if config.randomize_n_order ~= nil then config.randomize_n_order else false
	if type(randomize_n_order) ~= "boolean" then
		error(string.format("Benchmark '%s' randomize_n_order must be a boolean if provided", title), 2)
	end

	local interleave_mode = if config.interleave_mode ~= nil then config.interleave_mode else "chunk"
	if interleave_mode ~= "chunk" then
		error(string.format("Benchmark '%s' interleave_mode must be 'chunk'", title), 2)
	end

	local raw_profiles = config.profiles
	if type(raw_profiles) ~= "table" or #raw_profiles == 0 then
		error(string.format("Benchmark '%s' requires a non-empty 'profiles' array", title), 2)
	end

	local profiles = table.create(#raw_profiles) :: { BenchmarkProfile }
	local profile_index_by_name: { [string]: number } = {}
	for profile_index, raw_profile in ipairs(raw_profiles) do
		if type(raw_profile) ~= "table" then
			error(
				string.format("Benchmark '%s' has an invalid profile at index %d", title, profile_index),
				2
			)
		end

		local name = raw_profile.name
		if type(name) ~= "string" or #name == 0 then
			error(
				string.format("Benchmark '%s' profile at index %d requires a non-empty 'name'", title, profile_index),
				2
			)
		end
		if profile_index_by_name[name] ~= nil then
			error(string.format("Benchmark '%s' has duplicate profile name '%s'", title, name), 2)
		end

		local setup = raw_profile.setup
		if type(setup) ~= "function" then
			error(string.format("Benchmark '%s' profile '%s' requires a 'setup' function", title, name), 2)
		end

		local run = raw_profile.run
		if type(run) ~= "function" then
			error(string.format("Benchmark '%s' profile '%s' requires a 'run' function", title, name), 2)
		end

		local raw_arg_count = raw_profile.arg_count
		if raw_arg_count ~= nil and type(raw_arg_count) ~= "number" then
			error(string.format("Benchmark '%s' profile '%s' arg_count must be a number if provided", title, name), 2)
		end
		local arg_count = math.max(1, math.floor(raw_arg_count or 1))

		local subtract_baseline = if raw_profile.subtract_baseline ~= nil then raw_profile.subtract_baseline else false
		if type(subtract_baseline) ~= "boolean" then
			error(
				string.format("Benchmark '%s' profile '%s' subtract_baseline must be a boolean if provided", title, name),
				2
			)
		end

		profiles[profile_index] = {
			name = name,
			setup = setup,
			run = run,
			arg_count = arg_count,
			subtract_baseline = subtract_baseline,
		}
		profile_index_by_name[name] = profile_index
	end

	local self = setmetatable({}, Benchmark) :: Benchmark
	self._title = title
	self._n_values = n_values
	self._profiles = profiles
	self._profile_index_by_name = profile_index_by_name
	self._randomize_n_order = randomize_n_order
	self._interleave_mode = interleave_mode
	self._dummy_sink = {}
	self._prepared = false

	local profile_count = #profiles
	local n_count = #n_values
	self._stats = create_stats_matrix(profile_count, n_count)
	self._adaptive_iterations = create_number_matrix(profile_count, n_count, 1)
	self._baseline_per_iteration = create_number_matrix(profile_count, n_count, 0)
	self._wall_per_iteration = create_number_matrix(profile_count, n_count, 0)
	self._chunk_size_per_n = create_number_matrix(profile_count, n_count, 256)

	self._target_seconds = 0.20
	self._calibration_seconds = 0.02
	self._sample_wall_seconds = 0.40
	self._min_iterations = 1
	self._max_iterations = 1_000_000
	self._warmup_seconds = 0.01
	self._jit_warmup_runs = 1
	self._baseline_interval_k = 4
	self._shuffle_seed = 1_337

	Benchmark.reset(self)
	return self
end

function Benchmark._resolve_profile_index(self: Benchmark, profile_name: string): number
	if type(profile_name) ~= "string" or #profile_name == 0 then
		error(string.format("Benchmark '%s' requires a non-empty profile name", self._title), 3)
	end
	local profile_index = self._profile_index_by_name[profile_name]
	if profile_index == nil then
		error(string.format("Unknown profile '%s' for benchmark '%s'", profile_name, self._title), 3)
	end
	return profile_index
end

function Benchmark.reset(self: Benchmark)
	for profile_index = 1, #self._profiles do
		local per_n_stats = self._stats[profile_index]
		for n_index = 1, #self._n_values do
			per_n_stats[n_index] = {}
		end
	end
end

function Benchmark.get_profile_names(self: Benchmark): { string }
	local names = table.create(#self._profiles) :: { string }
	for i, profile in ipairs(self._profiles) do
		names[i] = profile.name
	end
	return names
end

function Benchmark._record_result(self: Benchmark, profile_index: number, n_index: number, value: number)
	insert_sorted(self._stats[profile_index][n_index], value)
end

function Benchmark.get_percentile(
	self: Benchmark,
	profile_name: string,
	n_index: number,
	percentile: number
): number
	local profile_index = Benchmark._resolve_profile_index(self, profile_name)

	if type(n_index) ~= "number" then
		error(string.format("Benchmark '%s' n_index must be a number", self._title), 2)
	end
	local n_idx = math.floor(n_index)
	if n_idx < 1 or n_idx > #self._n_values then
		error(
			string.format(
				"Benchmark '%s' n_index %d out of range (expected 1..%d)",
				self._title,
				n_idx,
				#self._n_values
			),
			2
		)
	end

	if type(percentile) ~= "number" or percentile ~= percentile then
		error(string.format("Benchmark '%s' percentile must be a number", self._title), 2)
	end

	local stat = self._stats[profile_index][n_idx]
	if #stat == 0 then
		return 0
	end
	return stat[percentile_index(#stat, percentile)]
end

function Benchmark.get_percentiles(self: Benchmark, profile_name: string, percentile: number): { number }
	local profile_index = Benchmark._resolve_profile_index(self, profile_name)
	if type(percentile) ~= "number" or percentile ~= percentile then
		error(string.format("Benchmark '%s' percentile must be a number", self._title), 2)
	end

	local results = table.create(#self._n_values) :: { number }
	for n_index = 1, #self._n_values do
		local stat = self._stats[profile_index][n_index]
		if #stat == 0 then
			results[n_index] = 0
		else
			results[n_index] = stat[percentile_index(#stat, percentile)]
		end
	end
	return results
end

function Benchmark.get_samples(self: Benchmark, profile_name: string, n_index: number?): { number }
	local profile_index = Benchmark._resolve_profile_index(self, profile_name)
	local resolved_n_index = if n_index ~= nil then n_index else 1
	if type(resolved_n_index) ~= "number" then
		error(string.format("Benchmark '%s' n_index must be a number", self._title), 2)
	end
	local n_idx = math.floor(resolved_n_index)
	if n_idx < 1 or n_idx > #self._n_values then
		error(
			string.format(
				"Benchmark '%s' n_index %d out of range (expected 1..%d)",
				self._title,
				n_idx,
				#self._n_values
			),
			2
		)
	end
	return table.clone(self._stats[profile_index][n_idx])
end

function Benchmark._prepare_args_for_n(
	self: Benchmark,
	profile: BenchmarkProfile,
	n: number,
	iterations: number
): { { any } }
	local setup_func = profile.setup
	local arg_count = profile.arg_count
	local all_args = table.create(iterations) :: { { any } }

	for i = 1, iterations do
		local args = { setup_func(n) }
		-- Pad with 0 to prevent sparse arrays and ensure sequential array allocation.
		for j = 1, arg_count do
			if args[j] == nil then
				args[j] = 0
			end
		end
		all_args[i] = args
	end

	return all_args
end

function Benchmark._measure_batch(
	self: Benchmark,
	all_args: { { any } },
	iterations: number,
	arg_count: number,
	fn: BenchmarkRun
): number
	local start_time = os.clock()
	local sink = self._dummy_sink

	for i = 1, iterations do
		sink[1] = fn(table.unpack(all_args[i], 1, arg_count))
	end

	return os.clock() - start_time
end

function Benchmark.prepare(self: Benchmark, options: BenchmarkPrepareOptions?)
	local opts: BenchmarkPrepareOptions = (options or {}) :: any
	local preset = opts.preset or "normal"

	local p_target, p_cal, p_warmup, p_jit
	if preset == "fast" then
		p_target, p_cal, p_warmup, p_jit = 0.05, 0.01, 0.00, 1
	elseif preset == "thorough" then
		p_target, p_cal, p_warmup, p_jit = 1.00, 0.05, 0.05, 3
	else
		p_target, p_cal, p_warmup, p_jit = 0.20, 0.02, 0.01, 1
	end

	local target_seconds = opts.target_seconds or p_target
	local calibration_seconds = opts.calibration_seconds or p_cal
	local warmup_seconds = opts.warmup_seconds or p_warmup
	local jit_warmup_runs = opts.jit_warmup_runs or p_jit
	local baseline_k = opts.baseline_k or self._baseline_interval_k

	if opts.baseline_k ~= nil and type(opts.baseline_k) ~= "number" then
		error(string.format("Benchmark '%s' baseline_k must be a number if provided", self._title), 2)
	end

	if target_seconds <= 0 then
		target_seconds = p_target
	end
	if calibration_seconds <= 0 then
		calibration_seconds = math.min(0.05, target_seconds)
	end
	if warmup_seconds < 0 then
		warmup_seconds = 0
	end
	jit_warmup_runs = clamp_int(jit_warmup_runs, 0, 256)
	baseline_k = clamp_int(baseline_k, 1, 1_000_000)

	local prepare_wall_seconds = math.max(calibration_seconds * 3, 0.05)
	local sample_wall_seconds = math.max(target_seconds * 2, 0.10)

	self._target_seconds = target_seconds
	self._calibration_seconds = calibration_seconds
	self._sample_wall_seconds = sample_wall_seconds
	self._warmup_seconds = warmup_seconds
	self._jit_warmup_runs = jit_warmup_runs
	self._baseline_interval_k = baseline_k

	local warmup_sink = 0
	local warmup_start = os.clock()
	while (os.clock() - warmup_start) < warmup_seconds do
		warmup_sink += 1
	end
	self._warmup_sink = warmup_sink

	for profile_index, profile in ipairs(self._profiles) do
		for n_index, n in ipairs(self._n_values) do
			for _ = 1, jit_warmup_runs do
				local args = { profile.setup(n) }
				for j = 1, profile.arg_count do
					if args[j] == nil then
						args[j] = 0
					end
				end
				self._dummy_sink[1] = profile.run(table.unpack(args, 1, profile.arg_count))
				self._dummy_sink[2] = noop_run(table.unpack(args, 1, profile.arg_count))
			end

			local probe_start = os.clock()
			local total_run_elapsed = 0
			local total_wall_elapsed = 0
			local total_baseline = 0
			local total_iterations = 0
			local chunk_iterations = 1

			while total_run_elapsed < calibration_seconds and total_iterations < self._max_iterations do
				if prepare_wall_seconds > 0 and (os.clock() - probe_start) >= prepare_wall_seconds then
					break
				end

				local remaining = self._max_iterations - total_iterations
				if remaining <= 0 then
					break
				end

				local chunk = math.min(chunk_iterations, remaining)
				local chunk_wall_start = os.clock()
				local all_args = Benchmark._prepare_args_for_n(self, profile, n, chunk)

				if profile.subtract_baseline then
					total_baseline += Benchmark._measure_batch(self, all_args, chunk, profile.arg_count, noop_run)
				end

				local chunk_run_elapsed = Benchmark._measure_batch(self, all_args, chunk, profile.arg_count, profile.run)
				total_run_elapsed += chunk_run_elapsed
				total_iterations += chunk
				total_wall_elapsed += os.clock() - chunk_wall_start
				chunk_iterations = math.min(chunk_iterations * 2, self._max_iterations)
			end

			local per_iteration, baseline_per_iteration, wall_per_iteration
			if total_iterations <= 0 then
				per_iteration = 1e-12
				baseline_per_iteration = 0
				wall_per_iteration = 1e-12
			else
				local net_elapsed = total_run_elapsed - total_baseline
				if net_elapsed <= 0 then
					net_elapsed = total_run_elapsed
				end
				if net_elapsed <= 0 then
					net_elapsed = 1e-12
				end

				per_iteration = net_elapsed / total_iterations
				baseline_per_iteration = total_baseline / total_iterations
				wall_per_iteration = total_wall_elapsed / total_iterations
				if wall_per_iteration <= 0 then
					wall_per_iteration = 1e-12
				end
			end

			local target_iters = target_seconds / per_iteration
			local wall_limited_iters = sample_wall_seconds / wall_per_iteration
			local estimated_iterations = clamp_int(
				math.min(target_iters, wall_limited_iters),
				self._min_iterations,
				self._max_iterations
			)
			self._adaptive_iterations[profile_index][n_index] = estimated_iterations
			self._baseline_per_iteration[profile_index][n_index] = baseline_per_iteration
			self._wall_per_iteration[profile_index][n_index] = wall_per_iteration

			local iters_for_1ms = math.ceil(0.001 / per_iteration)
			self._chunk_size_per_n[profile_index][n_index] = clamp_int(iters_for_1ms, 256, 50000)
		end
	end

	self._prepared = true
end

function Benchmark.run(self: Benchmark, iterations: number?)
	local n_order = table.create(#self._n_values) :: { number }
	for i = 1, #self._n_values do
		n_order[i] = i
	end
	if self._randomize_n_order then
		self._shuffle_seed = shuffle_in_place(n_order, self._shuffle_seed)
	end

	local profile_count = #self._profiles
	local base_profile_order = table.create(profile_count) :: { number }
	for i = 1, profile_count do
		base_profile_order[i] = i
	end

	for _, n_index in ipairs(n_order) do
		local n = self._n_values[n_index]

		local target_iterations = table.create(profile_count, 0) :: { number }
		local executed_iterations = table.create(profile_count, 0) :: { number }
		local elapsed_totals = table.create(profile_count, 0) :: { number }
		local baseline_totals = table.create(profile_count, 0) :: { number }
		local baseline_estimates = table.create(profile_count, 0) :: { number }
		local chunks_since_baseline = table.create(profile_count, 0) :: { number }
		local active_profile = table.create(profile_count, true) :: { boolean }
		local sample_start = table.create(profile_count, 0) :: { number }
		local active_count = profile_count

		for profile_index, profile in ipairs(self._profiles) do
			local per_n_iterations = if iterations ~= nil
				then clamp_int(iterations :: number, self._min_iterations, self._max_iterations)
				elseif self._prepared
				then self._adaptive_iterations[profile_index][n_index]
				else self._min_iterations

			if self._prepared then
				local wall_per_iteration = self._wall_per_iteration[profile_index][n_index] or 0
				if wall_per_iteration > 0 and self._sample_wall_seconds > 0 then
					local max_by_wall = clamp_int(
						self._sample_wall_seconds / wall_per_iteration,
						self._min_iterations,
						self._max_iterations
					)
					if max_by_wall < per_n_iterations then
						per_n_iterations = max_by_wall
					end
				end
			end

				target_iterations[profile_index] = per_n_iterations
				sample_start[profile_index] = os.clock()
				active_profile[profile_index] = true
				executed_iterations[profile_index] = 0
				elapsed_totals[profile_index] = 0
				baseline_totals[profile_index] = 0
				baseline_estimates[profile_index] = self._baseline_per_iteration[profile_index][n_index] or 0
				chunks_since_baseline[profile_index] = 0
			end

		self._shuffle_seed = shuffle_in_place(base_profile_order, self._shuffle_seed)
		local chunk_round = 0

		while active_count > 0 do
			chunk_round += 1
			local made_progress = false

			for order_offset = 1, profile_count do
				local order_index = ((order_offset + chunk_round - 2) % profile_count) + 1
				local profile_index = base_profile_order[order_index]
				if active_profile[profile_index] then
					local target = target_iterations[profile_index]
						if executed_iterations[profile_index] >= target then
							active_profile[profile_index] = false
							active_count -= 1
						else
							if self._prepared and self._sample_wall_seconds > 0 and executed_iterations[profile_index] > 0 then
								if (os.clock() - sample_start[profile_index]) >= self._sample_wall_seconds then
									active_profile[profile_index] = false
									active_count -= 1
								end
							end

							if active_profile[profile_index] then
								local remaining = target - executed_iterations[profile_index]
							if remaining <= 0 then
								active_profile[profile_index] = false
								active_count -= 1
								else
									local profile = self._profiles[profile_index]
									local current_chunk_size = self._chunk_size_per_n[profile_index][n_index] or 256
									local chunk = math.min(current_chunk_size, remaining)
									local all_args = Benchmark._prepare_args_for_n(self, profile, n, chunk)

									if profile.subtract_baseline then
										if self._prepared then
											local chunk_counter = chunks_since_baseline[profile_index] + 1
											local baseline_estimate = baseline_estimates[profile_index]
											local needs_refresh = chunk_counter >= self._baseline_interval_k
												or baseline_estimate <= 0
												or baseline_estimate ~= baseline_estimate
												or baseline_estimate == math.huge

											if needs_refresh then
												local baseline_elapsed = Benchmark._measure_batch(
													self,
													all_args,
													chunk,
													profile.arg_count,
													noop_run
												)
												baseline_estimate = baseline_elapsed / chunk
												if baseline_estimate <= 0 or baseline_estimate ~= baseline_estimate then
													baseline_estimate = 0
												end
												baseline_estimates[profile_index] = baseline_estimate
												self._baseline_per_iteration[profile_index][n_index] = baseline_estimate
												chunks_since_baseline[profile_index] = 0
											else
												chunks_since_baseline[profile_index] = chunk_counter
											end

											baseline_totals[profile_index] += baseline_estimate * chunk
										else
											baseline_totals[profile_index] +=
												Benchmark._measure_batch(self, all_args, chunk, profile.arg_count, noop_run)
										end
									end

									elapsed_totals[profile_index] +=
										Benchmark._measure_batch(self, all_args, chunk, profile.arg_count, profile.run)
								executed_iterations[profile_index] += chunk
								made_progress = true

								if executed_iterations[profile_index] >= target then
									active_profile[profile_index] = false
									active_count -= 1
								end
							end
						end
					end
				end
			end

			if not made_progress and active_count > 0 then
				break
			end
		end

		for profile_index = 1, profile_count do
			local executed = executed_iterations[profile_index]
			if executed <= 0 then
				continue
			end

			local net_elapsed = elapsed_totals[profile_index] - baseline_totals[profile_index]
			if net_elapsed <= 0 then
				continue
			end

			Benchmark._record_result(self, profile_index, n_index, net_elapsed / executed)
		end
	end
end

return {
	Benchmark = Benchmark,
}
