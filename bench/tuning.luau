--!nocheck
--!nolint

--[[
  tuning.luau — joint threshold search harness for bint internals.tuning

  Usage:
    lune run bench/tuning.luau
]]

local mod = require("../src")
local benchr_mod = require("../libs/benchr")

local bint = mod.bint
local core = mod.core
local tuning = mod.tuning
local Benchmark = benchr_mod.Benchmark

local BASE = 2 ^ 24

local COARSE_PREPARE_OPTIONS = {
	preset = "normal",
	baseline_k = 1,
}

local REFINE_PREPARE_OPTIONS = {
	preset = "normal",
	baseline_k = 1,
}

local COARSE_ROUNDS = 3
local COARSE_TOP_FRACTION = 0.5

local REFINE_ROUNDS = 11
local REFINE_TOP_FRACTION = 0.4

local SHORTLIST_FRACTION = 0.2
local SHORTLIST_MUL_MIN = 12
local SHORTLIST_DIV_MIN = 16

-- Smart shortlist policy:
-- keep all clearly-competitive candidates, then clamp into [min_keep, max_fraction].
local SMART_SHORTLIST_MAX_FRACTION = 0.40
local SMART_MEDIAN_SOFT_RATIO = 1.03
local SMART_MEDIAN_HARD_RATIO = 1.08
local SMART_WEIGHTED_MEAN_RATIO = 1.10
local SMART_P90_RATIO = 1.18
local SMART_PER_N_LOSS_RATIO = 1.22
local SMART_PER_N_MAX_STRONG_LOSS_FRACTION = 0.50

local MUL_N_VALUES = { 16, 24, 32, 40, 48, 64, 96, 128, 160, 224 }
local DIV_N_VALUES = { 64, 96, 128, 160, 224, 320 }

local MUL_FIXTURE_COUNT = 48
local DIV_FIXTURE_COUNT = 24

local MUL_SPLIT_VALUES = { 24, 28, 33 }
local MUL_KAR_VALUES = { 36, 40, 44, 48, 52 }
local MUL_TOOM_VALUES = { 112, 128, 145, 160, 176 }

local DIV_LEAF_VALUES = { 64, 80, 98, 120 }
local DIV_DISPATCH_VALUES = { 72, 84, 98, 112 }
local DIV_OFF_VALUES = { 0, 24, 40, 59, 72 }

local function make_uniform_weights(n_values)
	local out = {}
	for _, n in ipairs(n_values) do
		out[n] = 1
	end
	return out
end

-- Edit these maps if you want weighted tuning toward your real workload mix.
local MUL_N_WEIGHTS = make_uniform_weights(MUL_N_VALUES)
local DIV_N_WEIGHTS = make_uniform_weights(DIV_N_VALUES)

-- Progress reporting while candidates are being benchmarked.
local PROGRESS_ENABLED = true
local PROGRESS_INTERVAL_SECONDS = 15

local function hash_seed(text)
	local seed = 0x13579BDF
	for i = 1, #text do
		seed = (seed * 131 + string.byte(text, i)) % 2147483648
	end
	if seed == 0 then
		seed = 1
	end
	return seed
end

local function make_rng(seed)
	local state = seed
	return function(min_value, max_value)
		state = (1103515245 * state + 12345) % 2147483648
		if max_value == nil then
			return (state % min_value) + 1
		end
		return min_value + (state % (max_value - min_value + 1))
	end
end

local function make_random_limbs(rng, limbs_count)
	local limbs = table.create(limbs_count)
	for i = 1, limbs_count - 1 do
		limbs[i] = rng(0, BASE - 1)
	end
	limbs[limbs_count] = rng(1, BASE - 1)
	return limbs
end

local function build_mul_pools(n_values)
	local pools = {}
	for _, n in ipairs(n_values) do
		local rng = make_rng(hash_seed("mul:" .. tostring(n)))
		local pool = table.create(MUL_FIXTURE_COUNT)
		for i = 1, MUL_FIXTURE_COUNT do
			local a = bint.from_limbs(make_random_limbs(rng, n), 1)
			local b = bint.from_limbs(make_random_limbs(rng, n), 1)
			pool[i] = { a = a, b = b }
		end
		pools[n] = pool
	end
	return pools
end

local function build_div_pools(n_values)
	local pools = {}
	for _, n in ipairs(n_values) do
		local rhs_limbs = math.max(2, math.floor(n * 0.65))
		local rng = make_rng(hash_seed("div:" .. tostring(n)))
		local pool = table.create(DIV_FIXTURE_COUNT)
		for i = 1, DIV_FIXTURE_COUNT do
			local lhs = bint.from_limbs(make_random_limbs(rng, n), 1)
			local rhs = bint.from_limbs(make_random_limbs(rng, rhs_limbs), 1)
			pool[i] = { lhs = lhs, rhs = rhs }
		end
		pools[n] = pool
	end
	return pools
end

local function make_picker(pool)
	local index = 0
	local count = #pool
	return function()
		index += 1
		if index > count then
			index = 1
		end
		return pool[index]
	end
end

local function score_rounds(rounds, top_fraction)
	local sorted = table.clone(rounds)
	table.sort(sorted)
	local keep = math.max(1, math.ceil(#sorted * top_fraction))
	local sum = 0
	for i = 1, keep do
		sum += sorted[i]
	end
	return sum / keep
end

local function format_seconds(seconds)
	if seconds < 1e-6 then
		return string.format("%.2fns", seconds * 1e9)
	end
	if seconds < 1e-3 then
		return string.format("%.2fus", seconds * 1e6)
	end
	if seconds < 1 then
		return string.format("%.2fms", seconds * 1e3)
	end
	return string.format("%.4fs", seconds)
end

local function make_progress_state(label, total)
	return {
		label = label,
		total = total,
		start_time = os.clock(),
		next_tick = 0,
	}
end

local function emit_progress(state, completed)
	if not PROGRESS_ENABLED then
		return
	end
	local now = os.clock()
	local total = state.total
	local should_emit = completed == 0 or completed == total or now >= state.next_tick
	if not should_emit then
		return
	end

	local percent = if total > 0 then (completed / total) * 100 else 100
	local elapsed = now - state.start_time
	local eta_text = "N/A"
	if completed >= total then
		eta_text = "0s"
	elseif completed > 0 and elapsed > 0 then
		local eta = elapsed * (total - completed) / completed
		eta_text = format_seconds(eta)
	end

	print(string.format(
		"[progress] %s %d/%d (%.1f%%) elapsed=%s eta=%s",
		state.label,
		completed,
		total,
		percent,
		format_seconds(elapsed),
		eta_text
	))

	state.next_tick = now + PROGRESS_INTERVAL_SECONDS
end

local function merge_thresholds(base, overrides)
	local merged = table.clone(base)
	for key, value in pairs(overrides) do
		merged[key] = value
	end
	return merged
end

local function format_n_values(values)
	if #values == 0 then
		return "{}"
	end
	local parts = table.create(#values)
	for i, value in ipairs(values) do
		parts[i] = tostring(value)
	end
	return "{" .. table.concat(parts, ", ") .. "}"
end

local function values_median(values)
	local sorted = table.clone(values)
	table.sort(sorted)
	local count = #sorted
	if count == 0 then
		return 0
	end
	local mid = math.floor((count + 1) / 2)
	if count % 2 == 1 then
		return sorted[mid]
	end
	return (sorted[mid] + sorted[mid + 1]) / 2
end

local function values_percentile(values, q)
	local sorted = table.clone(values)
	table.sort(sorted)
	local count = #sorted
	if count == 0 then
		return 0
	end
	local index = math.max(1, math.min(count, math.ceil(count * q)))
	return sorted[index]
end

local function weighted_mean(n_values, per_n, n_weights)
	local weighted_sum = 0
	local total_weight = 0
	for _, n in ipairs(n_values) do
		local weight = (n_weights and n_weights[n]) or 1
		if weight > 0 then
			weighted_sum += per_n[n] * weight
			total_weight += weight
		end
	end
	if total_weight == 0 then
		return 0
	end
	return weighted_sum / total_weight
end

local function summarize_per_n(config, per_n)
	local values = table.create(#config.n_values)
	for i, n in ipairs(config.n_values) do
		local value = per_n[n]
		if value == nil then
			error(string.format("missing per-N sample for N=%s", tostring(n)))
		end
		values[i] = value
	end

	local med = values_median(values)
	local mean = weighted_mean(config.n_values, per_n, config.n_weights)
	local p90 = values_percentile(values, 0.9)

	return {
		median = med,
		weighted_mean = mean,
		p90 = p90,
	}
end

local function recompute_result_summaries(results_by_name, n_values, n_weights)
	for _, result in pairs(results_by_name) do
		local summary = summarize_per_n({
			n_values = n_values,
			n_weights = n_weights,
		}, result.per_n)
		result.median = summary.median
		result.weighted_mean = summary.weighted_mean
		result.p90 = summary.p90
	end
end

local function ranked_subset(candidates, results_by_name)
	local ranked = {}
	for _, candidate in ipairs(candidates) do
		local result = results_by_name[candidate.name]
		if result ~= nil then
			table.insert(ranked, {
				name = candidate.name,
				median = result.median,
				weighted_mean = result.weighted_mean,
				p90 = result.p90,
			})
		end
	end

	table.sort(ranked, function(a, b)
		if a.median ~= b.median then
			return a.median < b.median
		end
		if a.weighted_mean ~= b.weighted_mean then
			return a.weighted_mean < b.weighted_mean
		end
		if a.p90 ~= b.p90 then
			return a.p90 < b.p90
		end
		return a.name < b.name
	end)

	return ranked
end

local function compute_per_n_best(n_values, candidates, results_by_name)
	local out = {}
	for _, n in ipairs(n_values) do
		local best = math.huge
		for _, candidate in ipairs(candidates) do
			local value = results_by_name[candidate.name].per_n[n]
			if value < best then
				best = value
			end
		end
		out[n] = best
	end
	return out
end

local function safe_ratio(value, baseline)
	if baseline <= 0 then
		return math.huge
	end
	return value / baseline
end

local function run_search(config)
	local original = tuning.get_thresholds()
	local results_by_name = {}
	local progress = make_progress_state(config.progress_label or config.title, #config.candidates)
	local rounds = config.rounds or REFINE_ROUNDS
	local top_fraction = config.top_fraction or REFINE_TOP_FRACTION
	local prepare_options = config.prepare_options or REFINE_PREPARE_OPTIONS

	local ok, err = pcall(function()
		emit_progress(progress, 0)
		for candidate_index, candidate in ipairs(config.candidates) do
			local run_n_values = config.n_values
			local thresholds = merge_thresholds(config.base_thresholds, candidate.overrides)
			tuning.set_thresholds(thresholds)

			local pickers = {}
			for _, n in ipairs(run_n_values) do
				pickers[n] = make_picker(config.pools[n])
			end

			local bench = Benchmark.new({
				title = config.title .. " / " .. candidate.name,
				n_values = run_n_values,
				randomize_n_order = false,
				profiles = {
					{
						name = "bint",
						setup = function(n)
							return config.setup_from_fixture(pickers[n]())
						end,
						run = config.run,
						arg_count = config.arg_count,
						subtract_baseline = true,
					},
				},
			})

			bench:prepare(prepare_options)
			for _ = 1, rounds do
				bench:run()
			end

			local per_n = {}
			for n_index, n in ipairs(run_n_values) do
				local samples = bench:get_samples("bint", n_index)
				per_n[n] = score_rounds(samples, top_fraction)
			end

			local summary = summarize_per_n({
				n_values = run_n_values,
				n_weights = config.n_weights,
			}, per_n)
			results_by_name[candidate.name] = {
				candidate = candidate,
				thresholds = thresholds,
				per_n = per_n,
				median = summary.median,
				weighted_mean = summary.weighted_mean,
				p90 = summary.p90,
			}

			emit_progress(progress, candidate_index)
		end
	end)

	tuning.set_thresholds(original)
	if not ok then
		error(err)
	end

	recompute_result_summaries(results_by_name, config.n_values, config.n_weights)

	return {
		results_by_name = results_by_name,
		scoring_n_values = config.n_values,
		disabled_n_values = {},
		filter_events = {},
	}
end

local function rank_results(candidates, results_by_name)
	return ranked_subset(candidates, results_by_name)
end

local function shortlist_candidates_smart(config)
	local candidates = config.candidates
	local results_by_name = config.results_by_name
	local n_values = config.n_values
	local min_keep = config.min_keep
	local max_fraction = config.max_fraction or SMART_SHORTLIST_MAX_FRACTION

	local ranked = rank_results(candidates, results_by_name)
	local winner = ranked[1]
	local winner_median = winner.median
	local winner_mean = winner.weighted_mean
	local winner_p90 = winner.p90
	local per_n_best = compute_per_n_best(n_values, candidates, results_by_name)
	local strong_loss_cap = math.max(1, math.floor(#n_values * SMART_PER_N_MAX_STRONG_LOSS_FRACTION + 0.5))
	local rule_kept_count = 0

	for _, row in ipairs(ranked) do
		local med_ratio = safe_ratio(row.median, winner_median)
		local mean_ratio = safe_ratio(row.weighted_mean, winner_mean)
		local p90_ratio = safe_ratio(row.p90, winner_p90)
		local strong_losses = 0
		local per_n = results_by_name[row.name].per_n
		for _, n in ipairs(n_values) do
			local best = per_n_best[n]
			local value = per_n[n]
			if best > 0 and value > (best * SMART_PER_N_LOSS_RATIO) then
				strong_losses += 1
			end
		end

		local qualifies = med_ratio <= SMART_MEDIAN_SOFT_RATIO
			or (
				med_ratio <= SMART_MEDIAN_HARD_RATIO
				and mean_ratio <= SMART_WEIGHTED_MEAN_RATIO
				and p90_ratio <= SMART_P90_RATIO
				and strong_losses <= strong_loss_cap
			)
		if qualifies then
			rule_kept_count += 1
		end
	end

	local max_keep = math.max(min_keep, math.ceil(#candidates * max_fraction))
	local keep_count = math.max(min_keep, rule_kept_count)
	local clamped = math.max(1, math.min(keep_count, max_keep, #ranked))

	local shortlisted = table.create(clamped)
	for i = 1, clamped do
		local name = ranked[i].name
		shortlisted[i] = results_by_name[name].candidate
	end

	return shortlisted, ranked, {
		rule_kept_count = rule_kept_count,
		keep_count = clamped,
		max_keep = max_keep,
		strong_loss_cap = strong_loss_cap,
	}
end

local function append_line(lines, text)
	lines[#lines + 1] = text
end

local function build_search_report(config, results_by_name)
	local lines = {}
	local rounds = config.rounds or REFINE_ROUNDS
	local top_fraction = config.top_fraction or REFINE_TOP_FRACTION
	append_line(lines, string.format("== %s ==", config.title))
	append_line(lines, string.format("rounds=%d, top %.0f%% averaged", rounds, top_fraction * 100))
	append_line(lines, "ranking metric: median(per-N) -> weighted mean(per-N) -> p90(per-N)")
	append_line(lines, "")

	local ranked = rank_results(config.candidates, results_by_name)
	local winner = ranked[1]
	append_line(lines, string.format(
		"winner: %s (median=%s, weighted mean=%s, p90=%s)",
		winner.name,
		format_seconds(winner.median),
		format_seconds(winner.weighted_mean),
		format_seconds(winner.p90)
	))

	append_line(lines, "ranking:")
	for i, row in ipairs(ranked) do
		local slowdown = if i == 1 then "x1.000" else string.format("x%.3f", row.median / winner.median)
		append_line(lines, string.format(
			"  %-28s median=%10s  mean=%10s  p90=%10s  %s",
			row.name,
			format_seconds(row.median),
			format_seconds(row.weighted_mean),
			format_seconds(row.p90),
			slowdown
		))
	end

	append_line(lines, "")
	append_line(lines, "per-N winners:")
	for _, n in ipairs(config.n_values) do
		local best_name = nil
		local best_value = math.huge
		for _, candidate in ipairs(config.candidates) do
			local value = results_by_name[candidate.name].per_n[n]
			if value < best_value then
				best_value = value
				best_name = candidate.name
			end
		end
		append_line(lines, string.format("  N=%-4d -> %-28s %s", n, best_name, format_seconds(best_value)))
	end

	return results_by_name[winner.name], lines
end

local function make_mul_joint_candidates()
	local candidates = {}
	for _, split in ipairs(MUL_SPLIT_VALUES) do
		for _, kar in ipairs(MUL_KAR_VALUES) do
			for _, toom in ipairs(MUL_TOOM_VALUES) do
				if split < kar and kar < toom then
					table.insert(candidates, {
						name = string.format("split-%d kar-%d toom-%d", split, kar, toom),
						overrides = {
							mul_split_thr = split,
							karatsuba_thr = kar,
							toom3_thr = toom,
						},
					})
				end
			end
		end
	end
	return candidates
end

local function make_div_joint_candidates()
	local candidates = {}
	for _, leaf in ipairs(DIV_LEAF_VALUES) do
		for _, dispatch in ipairs(DIV_DISPATCH_VALUES) do
			for _, off in ipairs(DIV_OFF_VALUES) do
				table.insert(candidates, {
					name = string.format("leaf-%d dispatch-%d off-%d", leaf, dispatch, off),
					overrides = {
						burnikel_leaf_thr = leaf,
						burnikel_dispatch_thr = dispatch,
						burnikel_off = off,
					},
				})
			end
		end
	end
	return candidates
end

local function run_mul_joint(original, pools)
	local candidates = make_mul_joint_candidates()
	print(string.format("[progress] Mul joint search candidates: %d", #candidates))

	local coarse_outcome = run_search({
		title = "Mul coarse prefilter: (mul_split_thr, karatsuba_thr, toom3_thr)",
		progress_label = "Mul coarse prefilter",
		n_values = MUL_N_VALUES,
		n_weights = MUL_N_WEIGHTS,
		base_thresholds = original,
		candidates = candidates,
		pools = pools,
		prepare_options = COARSE_PREPARE_OPTIONS,
		rounds = COARSE_ROUNDS,
		top_fraction = COARSE_TOP_FRACTION,
		setup_from_fixture = function(fixture)
			return fixture.a, fixture.b
		end,
		run = function(lhs, rhs)
			return core.mul(lhs, rhs)
		end,
		arg_count = 2,
	})
	local coarse_results = coarse_outcome.results_by_name

	local shortlisted, coarse_ranked, shortlist_meta = shortlist_candidates_smart({
		candidates = candidates,
		results_by_name = coarse_results,
		n_values = MUL_N_VALUES,
		min_keep = SHORTLIST_MUL_MIN,
		max_fraction = math.max(SHORTLIST_FRACTION, SMART_SHORTLIST_MAX_FRACTION),
	})
	print(string.format("[progress] Mul shortlist: %d -> %d candidates", #candidates, #shortlisted))
	print(string.format(
		"[progress] Mul shortlist smart gate kept=%d (cap=%d, strong-loss-cap=%d N)",
		shortlist_meta.rule_kept_count,
		shortlist_meta.max_keep,
		shortlist_meta.strong_loss_cap
	))
	local top_preview = math.min(5, #coarse_ranked)
	for i = 1, top_preview do
		local row = coarse_ranked[i]
		print(string.format(
			"[progress] Mul shortlist #%d %s (median=%s, mean=%s, p90=%s)",
			i,
			row.name,
			format_seconds(row.median),
			format_seconds(row.weighted_mean),
			format_seconds(row.p90)
		))
	end

	local refine_outcome = run_search({
		title = "Mul refine: (mul_split_thr, karatsuba_thr, toom3_thr)",
		progress_label = "Mul refine",
		n_values = MUL_N_VALUES,
		n_weights = MUL_N_WEIGHTS,
		base_thresholds = original,
		candidates = shortlisted,
		pools = pools,
		prepare_options = REFINE_PREPARE_OPTIONS,
		rounds = REFINE_ROUNDS,
		top_fraction = REFINE_TOP_FRACTION,
		setup_from_fixture = function(fixture)
			return fixture.a, fixture.b
		end,
		run = function(lhs, rhs)
			return core.mul(lhs, rhs)
		end,
		arg_count = 2,
	})
	local refine_results = refine_outcome.results_by_name

	local best, lines = build_search_report({
		title = "Mul refine: (mul_split_thr, karatsuba_thr, toom3_thr)",
		n_values = MUL_N_VALUES,
		candidates = shortlisted,
		rounds = REFINE_ROUNDS,
		top_fraction = REFINE_TOP_FRACTION,
	}, refine_results)

	append_line(lines, "")
	append_line(lines, string.format("prefilter: coarse rounds=%d top %.0f%% averaged, candidates=%d -> %d", COARSE_ROUNDS, COARSE_TOP_FRACTION * 100, #candidates, #shortlisted))
	append_line(lines, string.format("prefilter shortlist policy: smart gate kept=%d capped-to=%d", shortlist_meta.rule_kept_count, shortlist_meta.keep_count))
	append_line(lines, string.format("prefilter scoring N set=%s (fixed, no N pruning)", format_n_values(MUL_N_VALUES)))
	append_line(lines, string.format("selected mul_split_thr=%s", tostring(best.thresholds.mul_split_thr)))
	append_line(lines, string.format("selected karatsuba_thr=%s", tostring(best.thresholds.karatsuba_thr)))
	append_line(lines, string.format("selected toom3_thr=%s", tostring(best.thresholds.toom3_thr)))

	return best.thresholds, lines
end

local function run_div_joint(base_thresholds, pools)
	local candidates = make_div_joint_candidates()
	print(string.format("[progress] Div joint search candidates: %d", #candidates))

	local coarse_outcome = run_search({
		title = "Div coarse prefilter: (burnikel_leaf_thr, burnikel_dispatch_thr, burnikel_off)",
		progress_label = "Div coarse prefilter",
		n_values = DIV_N_VALUES,
		n_weights = DIV_N_WEIGHTS,
		base_thresholds = base_thresholds,
		candidates = candidates,
		pools = pools,
		prepare_options = COARSE_PREPARE_OPTIONS,
		rounds = COARSE_ROUNDS,
		top_fraction = COARSE_TOP_FRACTION,
		setup_from_fixture = function(fixture)
			return fixture.lhs, fixture.rhs
		end,
		run = function(lhs, rhs)
			return core.idiv(lhs, rhs)
		end,
		arg_count = 2,
	})
	local coarse_results = coarse_outcome.results_by_name

	local shortlisted, coarse_ranked, shortlist_meta = shortlist_candidates_smart({
		candidates = candidates,
		results_by_name = coarse_results,
		n_values = DIV_N_VALUES,
		min_keep = SHORTLIST_DIV_MIN,
		max_fraction = math.max(SHORTLIST_FRACTION, SMART_SHORTLIST_MAX_FRACTION),
	})
	print(string.format("[progress] Div shortlist: %d -> %d candidates", #candidates, #shortlisted))
	print(string.format(
		"[progress] Div shortlist smart gate kept=%d (cap=%d, strong-loss-cap=%d N)",
		shortlist_meta.rule_kept_count,
		shortlist_meta.max_keep,
		shortlist_meta.strong_loss_cap
	))
	local top_preview = math.min(5, #coarse_ranked)
	for i = 1, top_preview do
		local row = coarse_ranked[i]
		print(string.format(
			"[progress] Div shortlist #%d %s (median=%s, mean=%s, p90=%s)",
			i,
			row.name,
			format_seconds(row.median),
			format_seconds(row.weighted_mean),
			format_seconds(row.p90)
		))
	end

	local refine_outcome = run_search({
		title = "Div refine: (burnikel_leaf_thr, burnikel_dispatch_thr, burnikel_off)",
		progress_label = "Div refine",
		n_values = DIV_N_VALUES,
		n_weights = DIV_N_WEIGHTS,
		base_thresholds = base_thresholds,
		candidates = shortlisted,
		pools = pools,
		prepare_options = REFINE_PREPARE_OPTIONS,
		rounds = REFINE_ROUNDS,
		top_fraction = REFINE_TOP_FRACTION,
		setup_from_fixture = function(fixture)
			return fixture.lhs, fixture.rhs
		end,
		run = function(lhs, rhs)
			return core.idiv(lhs, rhs)
		end,
		arg_count = 2,
	})
	local refine_results = refine_outcome.results_by_name

	local best, lines = build_search_report({
		title = "Div refine: (burnikel_leaf_thr, burnikel_dispatch_thr, burnikel_off)",
		n_values = DIV_N_VALUES,
		candidates = shortlisted,
		rounds = REFINE_ROUNDS,
		top_fraction = REFINE_TOP_FRACTION,
	}, refine_results)

	append_line(lines, "")
	append_line(lines, string.format("prefilter: coarse rounds=%d top %.0f%% averaged, candidates=%d -> %d", COARSE_ROUNDS, COARSE_TOP_FRACTION * 100, #candidates, #shortlisted))
	append_line(lines, string.format("prefilter shortlist policy: smart gate kept=%d capped-to=%d", shortlist_meta.rule_kept_count, shortlist_meta.keep_count))
	append_line(lines, string.format("prefilter scoring N set=%s (fixed, no N pruning)", format_n_values(DIV_N_VALUES)))
	append_line(lines, string.format("selected burnikel_leaf_thr=%s", tostring(best.thresholds.burnikel_leaf_thr)))
	append_line(lines, string.format("selected burnikel_dispatch_thr=%s", tostring(best.thresholds.burnikel_dispatch_thr)))
	append_line(lines, string.format("selected burnikel_off=%s", tostring(best.thresholds.burnikel_off)))

	return best.thresholds, lines
end

print("bint threshold tuning joint search")
print("Two-phase tuning: coarse prefilter then refine shortlist.")
print("N values are fixed; only candidates are pruned using a smart shortlist gate.")
print("Progress updates stream during execution; full ranking report prints once at the end.")

local original = tuning.get_thresholds()
local mul_pools = build_mul_pools(MUL_N_VALUES)
local div_pools = build_div_pools(DIV_N_VALUES)

local report_lines = {}
append_line(report_lines, "bint threshold tuning joint search")
append_line(report_lines, "This benchmark jointly tunes mul and div thresholds using coarse prefilter + refine shortlist and restores original thresholds afterward.")
append_line(report_lines, "Scoring uses per-N median as primary metric, with weighted mean and p90 as tie-break/reporting.")
append_line(report_lines, "N values are fixed across all stages (no N pruning).")
append_line(report_lines, "Coarse stage prunes candidates with a smart gate, then refine reruns shortlisted candidates.")
append_line(report_lines, "")

local tuned_mul, mul_lines = run_mul_joint(original, mul_pools)
for _, line in ipairs(mul_lines) do
	append_line(report_lines, line)
end
append_line(report_lines, "")

local tuned_all, div_lines = run_div_joint(tuned_mul, div_pools)
for _, line in ipairs(div_lines) do
	append_line(report_lines, line)
end
append_line(report_lines, "")

append_line(report_lines, "== Final suggested thresholds ==")
append_line(report_lines, string.format("mul_split_thr=%s", tostring(tuned_all.mul_split_thr)))
append_line(report_lines, string.format("karatsuba_thr=%s", tostring(tuned_all.karatsuba_thr)))
append_line(report_lines, string.format("toom3_thr=%s", tostring(tuned_all.toom3_thr)))
append_line(report_lines, string.format("sqrt_kar_thr=%s", tostring(tuned_all.sqrt_kar_thr)))
append_line(report_lines, string.format("burnikel_dispatch_thr=%s", tostring(tuned_all.burnikel_dispatch_thr)))
append_line(report_lines, string.format("burnikel_leaf_thr=%s", tostring(tuned_all.burnikel_leaf_thr)))
append_line(report_lines, string.format("burnikel_off=%s", tostring(tuned_all.burnikel_off)))

print("\n" .. table.concat(report_lines, "\n"))

-- always leave the module in its pre-run state
tuning.set_thresholds(original)
