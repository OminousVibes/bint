--!strict

--[[
  setup.luau — download the libraries that bench/cmp.luau compares bint against

  Usage:
    lune run bench/setup

  Replaces the gitignored bench/base folder. Every library is pinned to a commit so results stay
  comparable between machines and over time.
]]

local fs = require("@lune/fs")
local net = require("@lune/net")

type Edit = { find: string, replace: string }
type File = { from: string, to: string, edit: Edit? }
type Library = { repo: string, commit: string, files: { File } }

local BASE_DIR = "bench/base"

local LIBRARIES: { Library } = {
	{
		repo = "zenithhhhchannhhhh/helloGMP", -- MIT
		commit = "bfab6948b04dcf92baf4c670fd7bacf88f08d76b",
		files = {
			{ from = "src/helloGMP/base_settings.lua", to = "helloGMP/base_settings.luau" },
			{
				from = "src/helloGMP/hello_mpz.lua",
				to = "helloGMP/hello_mpz.luau",
				-- Lune has no `script` global.
				edit = { find = "require(script.Parent.base_settings)", replace = 'require("./base_settings")' },
			},
		},
	},
	{
		repo = "fosterchild1/AptInt", -- Unlicense
		commit = "b06035c4b971a13e3d8463a77fe5278823230d9f",
		files = {
			{
				from = "src/AptInt.luau",
				to = "aptint/AptInt.luau",
				-- 0 + x returned a copy that shares x's limbs, and in place it left self unchanged.
				edit = {
					find = [[
		local clone: AptInt = CopyAptInt(term)
		if inPlace then self = clone end

		return tclone(term)
]],
					replace = [[
		if inPlace then
			self.limbs = term.limbs
			self.signum = termSign
			return self
		end

		return CopyAptInt(term)
]],
				},
			},
			{ from = "src/Constants.luau", to = "aptint/Constants.luau" },
			{ from = "src/Type.luau", to = "aptint/Type.luau" },
			{ from = "src/Modules/Add.luau", to = "aptint/Modules/Add.luau" },
			{ from = "src/Modules/Cmp.luau", to = "aptint/Modules/Cmp.luau" },
			{ from = "src/Modules/Div.luau", to = "aptint/Modules/Div.luau" },
			{ from = "src/Modules/Mul.luau", to = "aptint/Modules/Mul.luau" },
			{ from = "src/Modules/Pow.luau", to = "aptint/Modules/Pow.luau" },
			{ from = "src/Modules/Sqrt.luau", to = "aptint/Modules/Sqrt.luau" },
			{ from = "src/Modules/Sub.luau", to = "aptint/Modules/Sub.luau" },
			{ from = "src/Modules/Utils.luau", to = "aptint/Modules/Utils.luau" },
		},
	},
	{
		repo = "RoStrap/Math", -- MIT
		commit = "4c6a96e63da25ee98362c06bcd79ceb0649db670",
		files = {
			{ from = "BigNum.lua", to = "BigNum.luau" },
		},
	},
}

local function download(library: Library, file: File): string
	local url = `https://raw.githubusercontent.com/{library.repo}/{library.commit}/{file.from}`
	local response = net.request(url)
	if not response.ok then
		error(`{url} returned {response.statusCode} {response.statusMessage}`)
	end
	return response.body
end

local function apply_edit(source: string, edit: Edit, name: string): string
	local first, last = string.find(source, edit.find, 1, true)
	if not first or not last or string.find(source, edit.find, last + 1, true) then
		error(`{name}: expected the text to edit exactly once`)
	end
	return string.sub(source, 1, first - 1) .. edit.replace .. string.sub(source, last + 1)
end

if not fs.isFile("bench/setup.luau") then
	error("run this from the repository root")
end

-- Fetch everything before touching the folder, so a failed download leaves the old one in place.
local sources: { [string]: string } = {}
for _, library in LIBRARIES do
	print(`Downloading {library.repo} @ {string.sub(library.commit, 1, 7)}`)
	for _, file in library.files do
		local source = download(library, file)
		sources[file.to] = if file.edit then apply_edit(source, file.edit, file.from) else source
	end
end

if fs.isDir(BASE_DIR) then
	fs.removeDir(BASE_DIR)
end
for path, source in sources do
	local full_path = `{BASE_DIR}/{path}`
	fs.writeDir(string.match(full_path, "^(.*)/") :: string)
	fs.writeFile(full_path, source)
end

print(`Wrote {BASE_DIR}`)
