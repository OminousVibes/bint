--!nocheck
--!nolint

--[[
  cmp.luau — compare bint, helloGMP, AptInt, and BigNum

  Usage:
    lune run bench/setup    (once, to download the other libraries)
    lune run bench/cmp.luau
]]

local mod = require("../src")
local benchr_mod = require("../libs/benchr")
local stdio = require("@lune/stdio")

local loaded, hello_mpz, aptint, bignum = pcall(function()
	return require("./base/helloGMP/hello_mpz"), require("./base/aptint/AptInt"), require("./base/BigNum")
end)
if not loaded then
	error(`{hello_mpz}\n\nCould not load the libraries to compare against. Download them with: lune run bench/setup`, 0)
end

local bint = mod.bint
local core = mod.core
local safe_mul_schoolbook_split = mod.internals.algorithms.mul_schoolbook_split
local Benchmark = benchr_mod.Benchmark

local BENCH_ROUNDS = 9
local TOP_PERCENT = 0.25
local PREPARE_OPTIONS = {
	preset = "normal",
	baseline_k = 1,
}

local LABEL_WIDTH = 42
local TIME_WIDTH = 10
local WINNER_WIDTH = 8
local SPEEDUP_WIDTH = 12
local DOMINANCE_WIDTH = 6
local GAP_BEFORE_WINNER = "    "

local LIMB_BASE = 2 ^ 24
local LOG10_2 = math.log(2) / math.log(10)

local PROFILE_ORDER = { "b", "g", "a", "n" }
local PROFILE_LABEL = {
	b = "bint",
	g = "hello",
	a = "apt",
	n = "bignum",
}

local ROW_FORMAT = "%-" .. LABEL_WIDTH .. "s"
	.. string.rep("  %" .. TIME_WIDTH .. "s", #PROFILE_ORDER)
	.. GAP_BEFORE_WINNER .. "%-" .. WINNER_WIDTH .. "s  %-" .. SPEEDUP_WIDTH .. "s  %-" .. DOMINANCE_WIDTH .. "s"

local ASCII256_ALPHABET = (function()
	local chars = table.create(256)
	for i = 0, 255 do
		chars[i + 1] = string.char(i)
	end
	return table.concat(chars)
end)()

-- BigNum has a fixed width and wraps silently on overflow, so widen it past its default of 32 limbs
-- when the result needs more. The spare limb holds the sign and carries. Its limbs are base 2^24 like
-- bint's, but big-endian; copying them skips its parser, which is far too slow for large inputs.
local function to_bignum(value, result_digits)
	local width = math.max(32, math.ceil(result_digits / LOG10_2 / 24) + 1)
	local limbs = table.create(width, 0)
	for i, limb in ipairs(value.limbs) do
		limbs[width - i + 1] = limb
	end
	return bignum.new(limbs)
end

local function make_decimal(digits, seed)
	seed = seed or 0xCAFEBABE
	local chars = table.create(digits)

	seed = (1103515245 * seed + 12345) % 2147483648
	chars[1] = tostring((seed % 9) + 1)

	for i = 2, digits do
		seed = (1103515245 * seed + 12345) % 2147483648
		chars[i] = tostring(seed % 10)
	end

	return table.concat(chars)
end

local function hash_seed(text)
	local seed = 0x1234ABCD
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
		if min_value == nil and max_value == nil then
			return state
		end
		if max_value == nil then
			return (state % min_value) + 1
		end
		return min_value + (state % (max_value - min_value + 1))
	end
end

local function random_byte_string(rng, min_len, max_len)
	local len = rng(min_len, max_len)
	local chars = table.create(len)
	chars[1] = string.char(rng(1, 255))
	for i = 2, len do
		chars[i] = string.char(rng(0, 255))
	end
	return table.concat(chars)
end

local function random_decimal_for_digits(rng, digits)
	local resolved_digits = math.max(1, math.floor(digits))
	local chars = table.create(resolved_digits)
	chars[1] = tostring(rng(1, 9))
	for i = 2, resolved_digits do
		chars[i] = tostring(rng(0, 9))
	end
	return table.concat(chars)
end

local function random_byte_string_for_digits(rng, digits)
	local approx_bytes = math.max(1, digits * LOG10_2 / 8)
	local min_len = math.max(1, math.floor(approx_bytes * 0.95))
	local max_len = math.max(min_len, math.ceil(approx_bytes * 1.05))
	return random_byte_string(rng, min_len, max_len)
end

local function pool_size_for_digits(max_digits)
	if max_digits <= 20 then
		return 128
	end
	if max_digits <= 250 then
		return 64
	end
	if max_digits <= 2_500 then
		return 32
	end
	if max_digits <= 12_000 then
		return 16
	end
	return 8
end

local function build_pool(seed_label, count, make_fixture)
	local rng = make_rng(hash_seed(seed_label))
	local pool = table.create(count)
	for i = 1, count do
		pool[i] = make_fixture(rng, i)
	end
	return pool
end

local function make_pool_picker(pool)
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

local function score_rounds(rounds)
	local sorted = table.clone(rounds)
	table.sort(sorted)
	local keep = math.max(1, math.ceil(#sorted * TOP_PERCENT))
	local sum = 0
	for i = 1, keep do
		sum += sorted[i]
	end
	return {
		best = sorted[1],
		score = sum / keep,
		keep = keep,
		sorted = sorted,
		count = #sorted,
	}
end

local function format_duration(seconds)
	local function format_sig(value, unit_scale, unit)
		local scaled = value * unit_scale
		local abs_scaled = math.abs(scaled)
		if abs_scaled == 0 then
			return "0" .. unit
		end

		local digits = math.floor(math.log10(abs_scaled)) + 1
		local decimals = math.max(0, 4 - digits)
		return string.format("%." .. tostring(decimals) .. "f%s", scaled, unit)
	end

	local abs_seconds = math.abs(seconds)
	if abs_seconds < 1e-6 then
		return format_sig(seconds, 1e9, "ns")
	end
	if abs_seconds < 1e-3 then
		return format_sig(seconds, 1e6, "us")
	end
	if abs_seconds < 1 then
		return format_sig(seconds, 1e3, "ms")
	end
	return format_sig(seconds, 1, "s")
end

local function winner_result(results)
	local ranked = {}
	for _, key in ipairs(PROFILE_ORDER) do
		local result = results[key]
		if result then
			table.insert(ranked, {
				key = key,
				label = PROFILE_LABEL[key],
				score = result.score,
			})
		end
	end

	table.sort(ranked, function(left, right)
		return left.score < right.score
	end)

	return ranked[1], ranked[2]
end

local function speedup_text(winner, runner_up)
	if not runner_up then
		return "N/A"
	end
	return string.format("×%.2f", runner_up.score / winner.score)
end

local function dominance_text(results, winner, runner_up)
	if not runner_up then
		return "N/A"
	end

	local win_samples = results[winner.key].samples
	local lose_samples = results[runner_up.key].samples
	local total = #win_samples * #lose_samples
	if total <= 0 then
		return "N/A"
	end

	local wins = 0
	local ties = 0
	for _, left in ipairs(win_samples) do
		for _, right in ipairs(lose_samples) do
			if left < right then
				wins += 1
			elseif left == right then
				ties += 1
			end
		end
	end

	local dominance = ((wins + ties * 0.5) / total) * 100
	return string.format("%.1f%%", dominance)
end

local function score_cell(results, key)
	local result = results[key]
	if not result then
		return "N/A"
	end
	return format_duration(result.score)
end

local function show_progress(label, round_index)
	stdio.write(string.format("\rRunning %s (%d/%d)...", label, round_index, BENCH_ROUNDS))
end

local function clear_progress()
	stdio.write("\r" .. string.rep(" ", 120) .. "\r")
end

local function print_score_row(label, results)
	local winner, runner_up = winner_result(results)
	local winner_label = if winner then winner.label else "N/A"
	print(string.format(
		ROW_FORMAT,
		label,
		score_cell(results, "b"),
		score_cell(results, "g"),
		score_cell(results, "a"),
		score_cell(results, "n"),
		winner_label,
		speedup_text(winner, runner_up),
		dominance_text(results, winner, runner_up)
	))
end

local function collect_profiles(config)
	local profiles = {}
	for _, key in ipairs(PROFILE_ORDER) do
		local profile = config[key]
		if profile then
			table.insert(profiles, {
				key = key,
				setup = profile.setup,
				run = profile.run,
				arg_count = profile.arg_count or 1,
				max_n = profile.max_n or math.huge,
			})
		end
	end

	if #profiles == 0 then
		error(string.format("benchmark '%s' requires at least one profile", tostring(config.title)))
	end

	return profiles
end

local function run_group(config, profiles, n_values)
	local bench_profiles = table.create(#profiles)
	for i, profile in ipairs(profiles) do
		bench_profiles[i] = {
			name = profile.key,
			setup = profile.setup,
			run = profile.run,
			arg_count = profile.arg_count,
			subtract_baseline = true,
		}
	end

	local bench = Benchmark.new({
		title = config.title,
		n_values = n_values,
		randomize_n_order = false,
		profiles = bench_profiles,
	})
	bench:prepare(config.prepare_options or PREPARE_OPTIONS)

	local progress_label = config.progress_label or config.title
	for round = 1, BENCH_ROUNDS do
		show_progress(progress_label, round)
		bench:run()
	end
	clear_progress()

	for n_index, n in ipairs(n_values) do
		local results = {}
		for _, profile in ipairs(profiles) do
			local samples = bench:get_samples(profile.key, n_index)
			local summary = score_rounds(samples)
			summary.samples = samples
			results[profile.key] = summary
		end

		local label = if config.label_for_n then config.label_for_n(n) else config.title
		print_score_row(label, results)
	end
end

local function run_matrix(config)
	local n_values = config.n_values
	if type(n_values) ~= "table" or #n_values == 0 then
		error(string.format("benchmark '%s' requires at least one N value", tostring(config.title)))
	end

	-- Profiles drop out above their max_n, so run each stretch of sizes that shares the same profiles
	-- as its own group. N only increases, so an equal count means the same profiles.
	local profiles = collect_profiles(config)
	local groups = {}
	for _, n in ipairs(n_values) do
		local active = {}
		for _, profile in ipairs(profiles) do
			if n <= profile.max_n then
				table.insert(active, profile)
			end
		end

		local group = groups[#groups]
		if group and #group.profiles == #active then
			table.insert(group.n_values, n)
		else
			table.insert(groups, { profiles = active, n_values = { n } })
		end
	end

	for _, group in ipairs(groups) do
		run_group(config, group.profiles, group.n_values)
	end
end

local DIGIT_N_VALUES = { 1, 16, 64, 256, 1024, 4096, 16384, 32768 }
local ISQRT_N_VALUES = { 1, 16, 64, 256, 1024, 4096, 16384, 32768 }
local POW_N_VALUES = { 1, 16, 64, 256, 1024, 4096 }
local DIVISION_N_VALUES = { 4, 64, 256, 1024, 4096, 16384, 32768 }
local BYTE_N_VALUES = { 4, 64, 256, 1024, 4096, 16384, 32768}

local function ensure_increasing_n_values(n_values, label)
	if type(n_values) ~= "table" or #n_values == 0 then
		error(string.format("%s requires a non-empty n_values array", tostring(label)))
	end

	for i, n in ipairs(n_values) do
		if type(n) ~= "number" or n ~= n then
			error(string.format("%s has invalid N at index %d", tostring(label), i))
		end
		local resolved = math.floor(n)
		if resolved < 1 then
			error(string.format("%s has non-positive N at index %d", tostring(label), i))
		end
		if i > 1 and resolved <= n_values[i - 1] then
			error(string.format("%s n_values must be strictly increasing (index %d)", tostring(label), i))
		end
	end
end

local FIXTURES_BY_DIGITS = {}
local function fixtures_for_digits(digits)
	local resolved_digits = math.floor(digits)
	local cached = FIXTURES_BY_DIGITS[resolved_digits]
	if cached then
		return cached
	end

	local decimal_pool_size = pool_size_for_digits(resolved_digits)
	local pair_pool = build_pool("pairs:d" .. tostring(resolved_digits), decimal_pool_size, function(rng)
		return {
			dec1 = random_decimal_for_digits(rng, resolved_digits),
			dec2 = random_decimal_for_digits(rng, resolved_digits),
		}
	end)

	local byte_pool_size = math.max(4, math.floor(decimal_pool_size / 2))
	local byte_pool = build_pool("bytes:d" .. tostring(resolved_digits), byte_pool_size, function(rng)
		return {
			be = random_byte_string_for_digits(rng, resolved_digits),
		}
	end)

	local created = {
		pairs = pair_pool,
		bytes = byte_pool,
	}
	FIXTURES_BY_DIGITS[resolved_digits] = created
	return created
end

local function make_pickers(n_values, fixture_kind)
	local pickers = {}
	for _, n in ipairs(n_values) do
		pickers[n] = make_pool_picker(fixtures_for_digits(n)[fixture_kind])
	end
	return pickers
end

local function next_fixture(pickers, n, fixture_kind)
	local pick = pickers[n]
	if not pick then
		error(string.format("missing %s fixtures for N=%s", fixture_kind, tostring(n)))
	end
	return pick()
end

local function run_size_fixture_section(config)
	print("\n-- " .. config.title)

	local n_values = config.n_values
	ensure_increasing_n_values(n_values, config.title)
	local fixture_kind = config.fixture_kind

	local matrix = {
		title = config.id or config.prefix,
		progress_label = config.progress_label or config.prefix,
		n_values = n_values,
		label_for_n = config.label_for_n or function(n)
			return string.format("%-5s N=%-5d", config.prefix, n)
		end,
	}
	for _, key in ipairs(PROFILE_ORDER) do
		local profile = config[key]
		if profile then
			local pickers = make_pickers(n_values, fixture_kind)
			matrix[key] = {
				setup = function(n)
					return profile.setup(next_fixture(pickers, n, fixture_kind), n)
				end,
				run = profile.run,
				arg_count = profile.arg_count,
				max_n = profile.max_n,
			}
		end
	end
	run_matrix(matrix)
end

-- In the helpers below, bignum_config is { run, max_n, result_scale }. max_n keeps one call under about 0.2s,
-- and result_scale is the size of the result in digits, relative to N.

local function run_binary_size_rows(title, prefix, n_values, b_run, g_run, a_run, bignum_config)
	run_size_fixture_section({
		title = title,
		prefix = prefix,
		n_values = n_values,
		fixture_kind = "pairs",
		b = if b_run
			then {
				setup = function(fixture)
					return bint(fixture.dec1), bint(fixture.dec2)
				end,
				run = b_run,
				arg_count = 2,
			}
			else nil,
		g = if g_run
			then {
				setup = function(fixture)
					return hello_mpz(fixture.dec1), hello_mpz(fixture.dec2)
				end,
				run = g_run,
				arg_count = 2,
			}
			else nil,
		a = if a_run
			then {
				setup = function(fixture)
					return aptint.new(fixture.dec1), aptint.new(fixture.dec2)
				end,
				run = a_run,
				arg_count = 2,
			}
			else nil,
		n = if bignum_config
			then {
				setup = function(fixture, n)
					local digits = n * (bignum_config.result_scale or 1)
					return to_bignum(bint(fixture.dec1), digits), to_bignum(bint(fixture.dec2), digits)
				end,
				run = bignum_config.run,
				arg_count = 2,
				max_n = bignum_config.max_n,
			}
			else nil,
	})
end

local function run_unary_decimal_rows(title, prefix, n_values, b_run, g_run, a_run, bignum_config)
	run_size_fixture_section({
		title = title,
		prefix = prefix,
		n_values = n_values,
		fixture_kind = "pairs",
		b = if b_run then { setup = function(fixture)
			return fixture.dec1
		end, run = b_run } else nil,
		g = if g_run then { setup = function(fixture)
			return fixture.dec1
		end, run = g_run } else nil,
		a = if a_run then { setup = function(fixture)
			return fixture.dec1
		end, run = a_run } else nil,
		n = if bignum_config then { setup = function(fixture)
			return fixture.dec1
		end, run = bignum_config.run, max_n = bignum_config.max_n } else nil,
	})
end

local function run_unary_object_rows(title, prefix, n_values, b_run, g_run, a_run, bignum_config)
	run_size_fixture_section({
		title = title,
		prefix = prefix,
		n_values = n_values,
		fixture_kind = "pairs",
		b = if b_run then {
			setup = function(fixture)
				return bint(fixture.dec1)
			end,
			run = b_run,
		} else nil,
		g = if g_run then {
			setup = function(fixture)
				return hello_mpz(fixture.dec1)
			end,
			run = g_run,
		} else nil,
		a = if a_run then {
			setup = function(fixture)
				return aptint.new(fixture.dec1)
			end,
			run = a_run,
		} else nil,
		n = if bignum_config then {
			setup = function(fixture, n)
				return to_bignum(bint(fixture.dec1), n)
			end,
			run = bignum_config.run,
			max_n = bignum_config.max_n,
		} else nil,
	})
end

local function run_unary_bytes_rows(title, prefix, n_values, b_run, g_run, a_run)
	run_size_fixture_section({
		title = title,
		prefix = prefix,
		n_values = n_values,
		fixture_kind = "bytes",
		b = if b_run then {
			setup = function(fixture)
				return fixture.be
			end,
			run = b_run,
		} else nil,
		g = if g_run then {
			setup = function(fixture)
				return fixture.be
			end,
			run = g_run,
		} else nil,
		a = if a_run then {
			setup = function(fixture)
				return fixture.be
			end,
			run = a_run,
		} else nil,
	})
end

print(string.format(
	"Scoring: %d rounds, %d%% fastest rounds averaged. N = base-10 digit count.\n",
	BENCH_ROUNDS,
	math.floor(TOP_PERCENT * 100 + 0.5)
))
print(stdio.style("bold") .. string.format(
	ROW_FORMAT,
	"Operation",
	"bint",
	"hello",
	"Apt",
	"BigNum",
	"winner",
	"speedup",
	"dom%"
) .. stdio.style("reset"))
print(string.rep("─", LABEL_WIDTH + (TIME_WIDTH + 2) * #PROFILE_ORDER + WINNER_WIDTH + SPEEDUP_WIDTH + DOMINANCE_WIDTH + #GAP_BEFORE_WINNER + 4))

run_binary_size_rows(
	"Addition",
	"add",
	DIGIT_N_VALUES,
	function(lhs, rhs)
		return lhs + rhs
	end,
	function(lhs, rhs)
		return lhs + rhs
	end,
	function(lhs, rhs)
		return lhs + rhs
	end,
	{
		run = function(lhs, rhs)
			return lhs + rhs
		end,
	}
)

run_binary_size_rows(
	"Subtraction",
	"sub",
	DIGIT_N_VALUES,
	function(lhs, rhs)
		return lhs - rhs
	end,
	function(lhs, rhs)
		return lhs - rhs
	end,
	function(lhs, rhs)
		return lhs - rhs
	end,
	{
		run = function(lhs, rhs)
			return lhs - rhs
		end,
	}
)

-- bint dispatch: schoolbook / Karatsuba / Toom-3 based on the current internals.tuning thresholds
-- helloGMP dispatch: small -> schoolbook, <=10 -> comba, <=40 -> comba, >40 -> Karatsuba
run_binary_size_rows(
	"Multiplication",
	"mul",
	DIGIT_N_VALUES,
	function(lhs, rhs)
		return lhs * rhs
	end,
	function(lhs, rhs)
		return lhs * rhs
	end,
	function(lhs, rhs)
		return lhs * rhs
	end,
	{
		run = function(lhs, rhs)
			return lhs * rhs
		end,
		max_n = 16384,
		result_scale = 2,
	}
)

print("\n-- Division")
do
	local division_n_values = DIVISION_N_VALUES
	ensure_increasing_n_values(division_n_values, "Division")
	local division_case_by_n = {}

	for _, lhs_digits in ipairs(division_n_values) do
		local rhs_digits = math.max(1, math.floor(lhs_digits / 4))
		local pool = build_pool("div:d" .. tostring(lhs_digits), math.max(4, pool_size_for_digits(lhs_digits)), function(rng)
			return {
				lhs = random_decimal_for_digits(rng, lhs_digits),
				rhs = random_decimal_for_digits(rng, rhs_digits),
			}
		end)

		division_case_by_n[lhs_digits] = {
			lhs_digits = lhs_digits,
			rhs_digits = rhs_digits,
			pick_b = make_pool_picker(pool),
			pick_g = make_pool_picker(pool),
			pick_a = make_pool_picker(pool),
			pick_n = make_pool_picker(pool),
		}
	end

	run_matrix({
		title = "div",
		progress_label = "div",
		n_values = division_n_values,
		label_for_n = function(n)
			local info = division_case_by_n[n]
			return string.format("div   N=%-5d (%d/%d dig)", n, info.lhs_digits, info.rhs_digits)
		end,
		b = {
			setup = function(n)
				local fixture = division_case_by_n[n].pick_b()
				return bint(fixture.lhs), bint(fixture.rhs)
			end,
			run = function(lhs, rhs)
				return core.idiv(lhs, rhs)
			end,
			arg_count = 2,
		},
		g = {
			setup = function(n)
				local fixture = division_case_by_n[n].pick_g()
				return hello_mpz(fixture.lhs), hello_mpz(fixture.rhs)
			end,
			run = function(lhs, rhs)
				local q, _ = hello_mpz.divmod(lhs, rhs)
				return q
			end,
			arg_count = 2,
		},
		a = {
			setup = function(n)
				local fixture = division_case_by_n[n].pick_a()
				return aptint.new(fixture.lhs), aptint.new(fixture.rhs)
			end,
			run = function(lhs, rhs)
				return lhs / rhs
			end,
			arg_count = 2,
		},
		n = {
			setup = function(n)
				local fixture = division_case_by_n[n].pick_n()
				return to_bignum(bint(fixture.lhs), n), to_bignum(bint(fixture.rhs), n)
			end,
			run = function(lhs, rhs)
				return lhs / rhs
			end,
			arg_count = 2,
			max_n = 1024,
		},
	})
end

print("\n-- Exponentiation (a^n)")
do
	local pow_exponent = 10
	local pow_n_values = POW_N_VALUES
	ensure_increasing_n_values(pow_n_values, "Exponentiation")
	local pow_exp_text = tostring(pow_exponent)
	local b_exp = bint(pow_exp_text)
	local g_exp = hello_mpz(pow_exp_text)
	local a_exp = aptint.new(pow_exp_text)
	local pick_b = make_pickers(pow_n_values, "pairs")
	local pick_g = make_pickers(pow_n_values, "pairs")
	local pick_a = make_pickers(pow_n_values, "pairs")
	local pick_n = make_pickers(pow_n_values, "pairs")

	run_matrix({
		title = string.format("pow   a^%-2d", pow_exponent),
		progress_label = string.format("pow^%d", pow_exponent),
		n_values = pow_n_values,
		label_for_n = function(n)
			local out_digits = n * pow_exponent
			return string.format("pow   a^%-2d N=%-5d (~%d dig)", pow_exponent, n, out_digits)
		end,
		b = {
			setup = function(n)
				return bint(next_fixture(pick_b, n, "pairs").dec1)
			end,
			run = function(base)
				return core.pow(base, b_exp)
			end,
		},
		g = {
			setup = function(n)
				return hello_mpz(next_fixture(pick_g, n, "pairs").dec1)
			end,
			run = function(base)
				return base:pow(g_exp)
			end,
		},
		a = {
			setup = function(n)
				return aptint.new(next_fixture(pick_a, n, "pairs").dec1)
			end,
			run = function(base)
				return base ^ a_exp
			end,
		},
		n = {
			setup = function(n)
				local digits = n * pow_exponent
				return to_bignum(bint(next_fixture(pick_n, n, "pairs").dec1), digits), to_bignum(b_exp, digits)
			end,
			run = function(base, exponent)
				return base ^ exponent
			end,
			arg_count = 2,
			max_n = 1024,
		},
	})
end

run_size_fixture_section({
	title = "Integer square root",
	prefix = "isqrt",
	n_values = ISQRT_N_VALUES,
	fixture_kind = "pairs",
	b = {
		setup = function(fixture)
			local a = bint(fixture.dec1)
			return a * a
		end,
		run = function(value)
			return core.sqrt(value)
		end,
	},
	g = {
		setup = function(fixture)
			local a = hello_mpz(fixture.dec1)
			return a * a
		end,
		run = function(value)
			return value:isqrt()
		end,
	},
	a = {
		setup = function(fixture)
			local a = aptint.new(fixture.dec1)
			return a * a
		end,
		run = function(value)
			return value:sqrt()
		end,
	},
})

run_unary_decimal_rows(
	"String -> bigint  (from_string)",
	"parse",
	DIGIT_N_VALUES,
	function(v)
		return bint(v)
	end,
	function(v)
		return hello_mpz(v)
	end,
	function(v)
		return aptint.new(v)
	end,
	{
		-- BigNum reads long numbers that start with 5-9 as negative unless a zero comes first.
		run = function(v)
			return bignum.new("0" .. v)
		end,
		max_n = 64,
	}
)

run_unary_object_rows(
	"bigint -> string  (base 10)",
	"format",
	DIGIT_N_VALUES,
	function(v)
		return bint.to_string(v)
	end,
	function(v)
		return v:toString()
	end,
	function(v)
		return v:ToString()
	end,
	{
		run = function(v)
			return tostring(v)
		end,
		max_n = 1024,
	}
)

run_unary_object_rows(
	"bigint -> bytes  (big-endian)",
	"to_be",
	BYTE_N_VALUES,
	function(v)
		return bint.to_be(v, true)
	end,
	function(v)
		return v:toBase(256, ASCII256_ALPHABET)
	end,
	nil
)

run_unary_bytes_rows(
	"bytes -> bigint  (big-endian)",
	"from_be",
	BYTE_N_VALUES,
	function(v)
		return bint.from_be(v)
	end,
	function(v)
		return hello_mpz.fromBase(v, 256, ASCII256_ALPHABET)
	end,
	nil
)

run_unary_object_rows(
	"to sci (lossy)",
	"sci",
	DIGIT_N_VALUES,
	function(v)
		return bint.to_sci(v)
	end,
	function(v)
		return v:toScientific()
	end,
	nil,
	{
		run = function(v)
			return v:toScientificNotation()
		end,
		max_n = 1024,
	}
)

print("\n-- Correctness quick-check")
do
	local checks = 0
	local failures = {}

	local function record_failure(lib, key, msg)
		table.insert(failures, string.format("%s %-7s %s", lib, key, msg))
	end

	local function check_isqrt(lib, key, n, root, root_plus_one, root_sq, root_plus_one_sq, expected)
		checks += 1
		if root_sq > n or root_plus_one_sq <= n then
			record_failure(lib, key, "violates isqrt inequality (r^2 <= n < (r+1)^2)")
			return
		end
		if expected and root ~= expected then
			record_failure(lib, key, "failed exact square check")
		end
	end

	local function run_isqrt_case(case)
		local one_b = bint.one()
		local one_g = hello_mpz("1")
		local one_a = aptint.new("1")

		local a_b = bint(case.a)
		local a_g = hello_mpz(case.a)
		local a_a = aptint.new(case.a)

		local n_b = a_b * a_b
		local n_g = a_g * a_g
		local n_a = a_a * a_a
		if case.minus_one then
			n_b -= one_b
			n_g -= one_g
			n_a -= one_a
		end

		local r_b = core.sqrt(n_b)
		local r_g = n_g:isqrt()
		local r_a = n_a:sqrt()
		check_isqrt("bint ", case.label, n_b, r_b, r_b + one_b, r_b * r_b, (r_b + one_b) * (r_b + one_b), case.expected and a_b or nil)
		check_isqrt("hello", case.label, n_g, r_g, r_g + one_g, r_g * r_g, (r_g + one_g) * (r_g + one_g), case.expected and a_g or nil)
		check_isqrt("apt  ", case.label, n_a, r_a, r_a + one_a, r_a * r_a, (r_a + one_a) * (r_a + one_a), case.expected and a_a or nil)
	end

	local function check_match(lib, key, got, expected, what)
		checks += 1
		if got ~= expected then
			record_failure(lib, key, string.format("%s mismatch against schoolbook-split oracle", what))
		end
	end

	local function max_limb_decimal(limb_count)
		local max_limb = LIMB_BASE - 1
		local limbs = table.create(limb_count, max_limb)
		return bint.to_string(bint.from_limbs(limbs, 1))
	end

	local function oracle_pow_simple(base_b, exp)
		local acc = bint.one()
		for _ = 1, exp do
			acc = safe_mul_schoolbook_split(acc, base_b)
		end
		return acc
	end

	local function run_pow_case(case)
		local base_dec = max_limb_decimal(case.limb_count)
		local exp_dec = tostring(case.exp)
		local base_b = bint(base_dec)
		local expected = bint.to_string(oracle_pow_simple(base_b, case.exp))

		local got_b = bint.to_string(core.pow(base_b, bint.from_int(case.exp)))
		local got_g = hello_mpz(base_dec):pow(hello_mpz(exp_dec)):toString()
		local got_a = (aptint.new(base_dec) ^ aptint.new(case.exp)):ToString()
		local got_n = tostring(to_bignum(base_b, #expected) ^ to_bignum(bint(exp_dec), #expected))

		check_match("bint ", case.label, got_b, expected, "pow")
		check_match("hello", case.label, got_g, expected, "pow")
		check_match("apt  ", case.label, got_a, expected, "pow")
		check_match("bignum", case.label, got_n, expected, "pow")
	end

	local function run_mul_case(case)
		local base_dec = max_limb_decimal(case.limb_count)
		local base_b = bint(base_dec)
		local lhs_b = safe_mul_schoolbook_split(base_b, base_b)
		local rhs_b = base_b
		local expected = bint.to_string(safe_mul_schoolbook_split(lhs_b, rhs_b))

		local lhs_dec = bint.to_string(lhs_b)
		local rhs_dec = bint.to_string(rhs_b)
		local got_b = bint.to_string(core.mul(lhs_b, rhs_b))
		local got_g = (hello_mpz(lhs_dec) * hello_mpz(rhs_dec)):toString()
		local got_a = (aptint.new(lhs_dec) * aptint.new(rhs_dec)):ToString()
		local got_n = tostring(to_bignum(lhs_b, #expected) * to_bignum(rhs_b, #expected))

		check_match("bint ", case.label, got_b, expected, "mul")
		check_match("hello", case.label, got_g, expected, "mul")
		check_match("apt  ", case.label, got_a, expected, "mul")
		check_match("bignum", case.label, got_n, expected, "mul")
	end

	-- Only keep the currently failing isqrt checks.
	local isqrt_cases = {
		{ label = "med-200d", a = make_decimal(200, 0x11111111), expected = true },
		{ label = "med-200d-neighbor", a = make_decimal(200, 0x11111111), minus_one = true },
		{ label = "large-2k", a = make_decimal(2000, 0x33333333), expected = true },
		{ label = "large-2k-neighbor", a = make_decimal(2000, 0x33333333), minus_one = true },
	}
	for _, case in ipairs(isqrt_cases) do
		run_isqrt_case(case)
	end

	local pow_cases = {
		{ label = "pow-base^34-1", limb_count = 34, exp = 3 },
	}
	for _, case in ipairs(pow_cases) do
		run_pow_case(case)
	end

	local mul_cases = {
		{ label = "mul-base^68x34", limb_count = 34 },
	}
	for _, case in ipairs(mul_cases) do
		run_mul_case(case)
	end

	print(string.format("Checks: %d, Failures: %d", checks, #failures))
	if #failures > 0 then
		for _, line in ipairs(failures) do
			print("  - " .. line)
		end
	end
end

print()
print("Done.")
