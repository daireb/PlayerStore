--[=[
	ClientStore

	Read-only ObservableTable that receives data from the server via
	a RemoteEvent. Provides get/listen/bind but no set -- only the
	internal replication handler mutates the underlying data.

	`predict` lays guesses over that data until the server settles them.
	While any is pending the store keeps the server's data apart from what
	it shows, and replays the guesses over each server write.
]=]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local DataValue = require(script.Parent.DataValue)
local deepClone = require(script.Parent.DeepClone)
local ObservableTable = require(script.Parent.ObservableTable)
local Validation = require(script.Parent.Validation)

--------------------------------------------------------------------------------
-- Types
--------------------------------------------------------------------------------

type Update = ObservableTable.Update
type Callback = (value: any, path: string, specificValue: any, specificPath: string, updates: { Update }?) -> ()

type Schema<T> = {
	template: T,
	mapPaths: { [string]: true },
	privatePaths: { [string]: true },
}

type ClientStoreConfig<T> = {
	schema: Schema<T>,
	storeId: string,
}

--- What the data would hold after the change, as the writes `trySetMany` takes. Nil when the change can't be made.
export type Rule<T> = (data: T) -> { Update }?

export type PredictOptions = {
	--- Seconds to wait for the server before the guess is dropped. Default: 5.
	timeout: number?,
}

export type Guess = {
	--- Send this with the request; the server passes it to `settle`.
	id: number,
	--- False once the server settled it, it timed out or was cancelled, and when it was never shown.
	isPending: (self: Guess) -> boolean,
	cancel: (self: Guess) -> (),
}

export type ClientStore<T> = {
	get: ((self: ClientStore<T>) -> T) & ((self: ClientStore<T>, path: string) -> any),
	listen: ((self: ClientStore<T>, callback: Callback) -> () -> ())
		& ((self: ClientStore<T>, path: string, callback: Callback) -> () -> ()),
	bind: ((self: ClientStore<T>, callback: Callback) -> () -> ())
		& ((self: ClientStore<T>, path: string, callback: Callback) -> () -> ()),
	predict: (self: ClientStore<T>, rule: Rule<T>, options: PredictOptions?) -> Guess,
	waitUntilLoaded: (self: ClientStore<T>, timeout: number?) -> boolean,
	isLoaded: (self: ClientStore<T>) -> boolean,
	Destroy: (self: ClientStore<T>) -> (),
}

--------------------------------------------------------------------------------
-- Implementation
--------------------------------------------------------------------------------

local ClientStore = {}
ClientStore.__index = ClientStore

local Guess = {}
Guess.__index = Guess

local DEFAULT_WAIT_SECONDS = 30
local DEFAULT_GUESS_SECONDS = 5

local function assertAlive(self: any)
	assert(not self._destroyed, "[PlayerStore] ClientStore has been destroyed")
end

local function lookup(root: any, path: string): any
	local current = root
	for _, key in string.split(path, "/") do
		if type(current) ~= "table" then
			return nil
		end
		current = current[key]
	end
	return current
end

--- Whether two values hold the same data. Tables that two roots share compare at once.
local function same(a: any, b: any): boolean
	if a == b then
		return true
	end
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	for key, value in a do
		if not same(value, b[key]) then
			return false
		end
	end
	for key in b do
		if a[key] == nil then
			return false
		end
	end
	return true
end

--- `node` with `value` at `keys`, from `index` on. It copies the tables on the way down and edits none, so
--- the old root still holds the old data and both share every other table. Returns a reason when the path
--- can't be written; `create` fills in missing tables, as a server delta may.
local function written(node: any, keys: { string }, index: number, value: any, create: boolean): (any, string?)
	if index > #keys then
		return value, nil
	end
	if node == nil and create then
		node = {}
	end
	if type(node) ~= "table" then
		return nil, "does not exist in the table"
	end
	if node[1] ~= nil then
		return nil, "cannot write inside an array; replace the whole array"
	end
	local child, reason = written(node[keys[index]], keys, index + 1, value, create)
	if reason then
		return nil, reason
	end
	local copy = table.clone(node)
	copy[keys[index]] = child
	return copy, nil
end

local function overlaps(a: string, b: string): boolean
	return a == b or string.sub(a, 1, #b + 1) == b .. "/" or string.sub(b, 1, #a + 1) == a .. "/"
end

function ClientStore.new<T>(config: ClientStoreConfig<T>)
	local schema = config.schema

	-- Build client template (exclude private paths)
	local clientTemplate = {}
	for key, value in schema.template :: any do
		if not schema.privatePaths[key] then
			clientTemplate[key] = deepClone(value)
		end
	end

	local observable = ObservableTable.wrap(clientTemplate)

	local self = setmetatable({
		_schema = schema,
		_observable = observable,
		--- The root that `get()` returns. Its identity never changes.
		_data = clientTemplate,
		_loaded = false,
		_destroyed = false,
		_remoteConnection = nil :: RBXScriptConnection?,
		--- Pending guesses, oldest first.
		_guesses = {} :: { any },
		_nextGuessId = 0,
		--- Set only while guesses are pending: the server's data, what is shown (it with the guesses
		--- replayed), and the paths those guesses wrote. Nothing edits a table under either root; every
		--- write copies its way down, so the two share what no guess touched.
		_real = nil :: any,
		_shown = nil :: any,
		_guessPaths = {} :: { string },
	}, ClientStore)

	local remoteName = `__PlayerStore_{config.storeId}`
	local remoteEvent = ReplicatedStorage:WaitForChild(remoteName, DEFAULT_WAIT_SECONDS)
	assert(
		remoteEvent ~= nil and remoteEvent:IsA("RemoteEvent"),
		`[PlayerStore] RemoteEvent {remoteName} was not found`
	)

	-- Subscribe before requesting the snapshot, including when the server loaded first.
	self._remoteConnection = remoteEvent.OnClientEvent:Connect(function(pathOrUpdates: string | { Update }, data: any)
		if self._destroyed then
			return
		end

		if typeof(pathOrUpdates) == "table" then
			if self._loaded then
				-- A batch that settles guesses names them in its second argument.
				self:_receive(pathOrUpdates, if typeof(data) == "table" then data else nil)
			end
			return
		end

		local path = pathOrUpdates :: string
		if path ~= "" and not self._loaded then
			return
		end

		if self._real == nil then
			observable:applyUpdate(path, data)
		elseif path == "" then
			self:_receiveRoot(data)
		else
			self:_receive({ { path = path, value = data } }, nil)
		end

		if not self._loaded and path == "" then
			self._loaded = true
		end
	end)
	remoteEvent:FireServer("snapshot")

	return self
end

--------------------------------------------------------------------------------
-- Prediction
--------------------------------------------------------------------------------

--- `root` with the guess's writes, and the paths it wrote. Returns `root` itself when the rule makes no
--- change here, and sets `guess._accepted` to whether the rule allowed the change at all.
function ClientStore._replay(self: any, guess: any, root: any): (any, { string })
	guess._accepted = false
	local thread = coroutine.create(guess._rule)
	local ok, updates = coroutine.resume(thread, root)
	local problem: string? = nil
	if coroutine.status(thread) ~= "dead" then
		-- Cancelled, not closed: the scheduler may hold it in a wait, and must never resume it.
		task.cancel(thread)
		problem = "its rule yielded"
	elseif not ok then
		problem = `its rule errored: {tostring(updates)}`
	elseif not updates then
		return root, {}
	elseif type(updates) ~= "table" then
		problem = "its rule must return a list of updates or nil"
	end

	local shown = root
	local paths: { string } = {}
	local claimed: { string } = {}
	if problem == nil then
		for index, update in ipairs(updates :: any) do
			local path = if type(update) == "table" then update.path else nil
			local valid, reason = DataValue.path(path)
			if not valid then
				problem = `update {index} is invalid: {reason}`
				break
			end
			for _, prior in claimed do
				if overlaps(prior, path) then
					problem = `its paths overlap: "{prior}" and "{path}"`
					break
				end
			end
			if problem then
				break
			end
			table.insert(claimed, path)

			local keys = string.split(path, "/")
			-- A rule shared with the server also writes fields this client never sees.
			if not self._schema.privatePaths[keys[1]] then
				local value = update.value
				local allowed, refusal = Validation.validateWrite(self._schema, path, value)
				if not allowed then
					problem = `invalid write to "{path}": {refusal}`
					break
				end
				if type(value) == "table" then
					value = deepClone(value)
				end
				local after, unwritable = written(shown, keys, 1, value, false)
				if unwritable then
					problem = `path "{path}" {unwritable}`
					break
				end
				shown = after
				table.insert(paths, path)
			end
		end
	end

	if problem then
		-- The server would refuse this too, so show nothing; it may hold again after a later write.
		if not guess._warned then
			guess._warned = true
			warn(`[PlayerStore] Prediction {guess.id} shows nothing: {problem}`)
		end
		return root, {}
	end
	guess._accepted = true
	return shown, paths
end

--- Shows `real` with every pending guess replayed over it. `paths` are the ones the server just wrote;
--- listeners hear of each path, written by the server or by a guess before or now, whose shown value changed.
function ClientStore._show(self: any, real: any, paths: { string })
	local previous = self._shown
	local shown = real
	local guessPaths: { string } = {}
	for _, guess in self._guesses do
		local wrote
		shown, wrote = self:_replay(guess, shown)
		table.move(wrote, 1, #wrote, #guessPaths + 1, guessPaths)
	end

	local changed: { Update } = {}
	local checked: { [string]: boolean } = {}
	for _, list in { paths, self._guessPaths, guessPaths } do
		for _, path in list do
			if not checked[path] then
				checked[path] = true
				local value = lookup(shown, path)
				if not same(lookup(previous, path), value) then
					table.insert(changed, { path = path, value = value })
				end
			end
		end
	end

	for _, update in changed do
		local root = string.split(update.path, "/")[1]
		self._data[root] = shown[root]
	end
	if #self._guesses == 0 then
		-- The public root holds the server's data again, so deltas go back to editing it in place.
		self._real, self._shown, self._guessPaths = nil, nil, {}
	else
		self._real, self._shown, self._guessPaths = real, shown, guessPaths
	end
	if #changed > 0 then
		self._observable:announce(changed)
	end
end

function ClientStore._forget(self: any, guess: any): boolean
	local index = table.find(self._guesses, guess)
	if index == nil then
		return false
	end
	table.remove(self._guesses, index)
	guess._pending = false
	local timer = guess._timer
	guess._timer = nil
	if timer then
		pcall(task.cancel, timer)
	end
	return true
end

function ClientStore._drop(self: any, guess: any)
	if self:_forget(guess) and self._real ~= nil then
		self:_show(self._real, {})
	end
end

--- A server batch. With no guess pending it is applied in place, as it always was.
function ClientStore._receive(self: any, updates: { Update }, settled: { number }?)
	if self._real == nil then
		self._observable:applyUpdates(updates)
		return
	end
	local real = self._real
	local paths = {}
	for _, update in ipairs(updates) do
		local valid, pathError = DataValue.path(update.path)
		if not valid then
			error(`[PlayerStore] Invalid path: {pathError}`)
		end
		local after, reason = written(real, string.split(update.path, "/"), 1, update.value, true)
		if reason then
			error(`Path "{update.path}" {reason}`)
		end
		real = after
		table.insert(paths, update.path)
	end
	-- The guesses go in the same step as the writes that answer them, so neither shows without the other.
	for _, id in settled or {} do
		for _, guess in self._guesses do
			if guess.id == id then
				self:_forget(guess)
				break
			end
		end
	end
	self:_show(real, paths)
end

--- A root snapshot while guesses are pending: they stay, replayed over the new data.
function ClientStore._receiveRoot(self: any, data: any)
	if typeof(data) ~= "table" then
		error("[PlayerStore] Root snapshot must be a table")
	end
	local paths = {}
	for key in data do
		table.insert(paths, key)
	end
	for key in self._data do
		if data[key] == nil then
			table.insert(paths, key)
		end
	end
	self:_show(table.clone(data), paths)
end

function Guess.isPending(self: any): boolean
	return self._pending
end

function Guess.cancel(self: any)
	if self._pending then
		self._store:_drop(self)
	end
end

--[=[
	Shows a change at once, before the server has made it. `rule` takes the data
	and returns the writes the change makes, or nil when it can't be made; it is
	run again over each server write until the guess ends, so it must not yield,
	must not edit the data it is given, and should give the same answer for the
	same data.

	Send the returned guess's `id` with the request. The server ends the guess
	by passing that id to `settle`; it also ends after `options.timeout` seconds
	(default 5), which is logged because it means no answer came, or on
	`guess:cancel()`. A guess is not kept, and `isPending()` is false at once,
	when the store has not loaded or the rule refuses the change.
]=]
function ClientStore.predict<T>(self: any, rule: Rule<T>, options: PredictOptions?): Guess
	assertAlive(self)
	assert(type(rule) == "function", "[PlayerStore] predict needs a rule function")
	local timeout = if options and options.timeout ~= nil then options.timeout else DEFAULT_GUESS_SECONDS
	assert(
		typeof(timeout) == "number" and timeout > 0 and timeout < math.huge,
		"[PlayerStore] predict timeout must be a positive, finite number"
	)

	self._nextGuessId += 1
	local guess = setmetatable({
		id = self._nextGuessId,
		_store = self,
		_rule = rule,
		_pending = false,
		_accepted = false,
		_warned = false,
		_timer = nil :: thread?,
	}, Guess)
	if not self._loaded then
		return guess :: any
	end

	if self._real == nil then
		-- From here the tables under the public root are shared with these roots and never edited.
		self._real = table.clone(self._data)
		self._shown = self._real
	end
	guess._pending = true
	table.insert(self._guesses, guess)
	self:_show(self._real, {})
	if guess._pending and not guess._accepted then
		self:_drop(guess)
	end
	if guess._pending then
		guess._timer = task.delay(timeout, function()
			guess._timer = nil
			if guess._pending then
				warn(`[PlayerStore] Prediction {guess.id} was not settled within {timeout} seconds; dropped`)
				self:_drop(guess)
			end
		end)
	end
	return guess :: any
end

--------------------------------------------------------------------------------
-- Reading
--------------------------------------------------------------------------------

function ClientStore.get<T>(self: any, path: string?): any
	assertAlive(self)
	return self._observable:get(path)
end

function ClientStore.listen<T>(self: any, pathOrCallback: string | Callback, maybeCallback: Callback?): () -> ()
	assertAlive(self)
	return self._observable:listen(pathOrCallback :: any, maybeCallback :: any)
end

function ClientStore.bind<T>(self: any, pathOrCallback: string | Callback, maybeCallback: Callback?): () -> ()
	assertAlive(self)
	return self._observable:bind(pathOrCallback :: any, maybeCallback :: any)
end

function ClientStore.waitUntilLoaded(self: any, timeout: number?): boolean
	if self._destroyed then
		return false
	end
	if self._loaded then
		return true
	end

	local waitSeconds = if timeout == nil then DEFAULT_WAIT_SECONDS else timeout
	assert(
		typeof(waitSeconds) == "number" and waitSeconds == waitSeconds and math.abs(waitSeconds) < math.huge,
		"[PlayerStore] waitUntilLoaded timeout must be a finite number"
	)
	if waitSeconds <= 0 then
		return false
	end

	local deadline = os.clock() + waitSeconds
	while not self._loaded and not self._destroyed do
		local remaining = deadline - os.clock()
		if remaining <= 0 then
			break
		end
		task.wait(math.min(0.05, remaining))
	end
	return self._loaded and not self._destroyed
end

function ClientStore.isLoaded(self: any): boolean
	return self._loaded and not self._destroyed
end

function ClientStore.Destroy(self: any)
	if self._destroyed then
		return
	end

	self._destroyed = true
	if self._remoteConnection then
		self._remoteConnection:Disconnect()
		self._remoteConnection = nil
	end
	for _, guess in table.clone(self._guesses) do
		self:_forget(guess)
	end
	self._real, self._shown = nil, nil
	self._observable:Destroy()
end

return ClientStore
