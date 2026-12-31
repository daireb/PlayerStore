--[=[
	Integration tests for ClientStore.
	
	These tests require the server-side ClientStoreTestServer to be running,
	which loads data and makes changes for us to verify on the client.
]=]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local PlayerStore = require(ReplicatedStorage.Packages.PlayerStore)
local TestSchema = require(ReplicatedStorage.Tests.Shared.TestSchema)
local TestRunner = require(ReplicatedStorage.Tests.Shared.TestRunner)

local t = TestRunner.new("ClientStore Integration")

-- The server test companion uses this storeId
local TEST_STORE_ID = "PlayerStoreClientTest"

--------------------------------------------------------------------------------
-- Setup: wait for server to create the RemoteEvent
--------------------------------------------------------------------------------

local clientStore = PlayerStore.createClientStore {
	schema = TestSchema,
	storeId = TEST_STORE_ID,
}

t:test("createClientStore returns store object", function()
	t:expectNotNil(clientStore, "store created")
	t:expectNotNil(clientStore.get, "has get")
	t:expectNotNil(clientStore.listen, "has listen")
	t:expectNotNil(clientStore.bind, "has bind")
	t:expectNotNil(clientStore.waitUntilLoaded, "has waitUntilLoaded")
	t:expectNotNil(clientStore.isLoaded, "has isLoaded")
end)

t:test("isLoaded reports readiness", function()
	local loaded = clientStore:isLoaded()
	t:expectEqual(typeof(loaded), "boolean", "isLoaded returns boolean")
end)

t:test("waitUntilLoaded yields and then returns", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")
	t:expect(clientStore:isLoaded(), "isLoaded true after wait")
end)

t:test("get() returns full data table after load", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")

	local data = clientStore:get()
	t:expectNotNil(data, "root data exists")
	t:expectEqual(typeof(data), "table", "root is a table")
end)

t:test("get(path) returns values from server", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")

	local cash = clientStore:get("Resources/Cash")
	t:expectNotNil(cash, "Cash exists")
	t:expectEqual(typeof(cash), "number", "Cash is a number")

	local selectedSlot = clientStore:get("SelectedSlot")
	t:expectEqual(selectedSlot, "Default", "SelectedSlot has default value")
end)

t:test("private data is NOT present on client", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")

	local settings = clientStore:get("Settings")
	t:expectNil(settings, "Settings not replicated to client")

	local codes = clientStore:get("Codes")
	t:expectNil(codes, "Codes not replicated to client")
end)

t:test("listen fires when server changes data", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")

	local receivedValue = nil
	local disconnect = clientStore:listen("Resources/Cash", function(value)
		receivedValue = value
	end)

	-- Signal the server to make a change (via a RemoteEvent)
	local signalRemote = ReplicatedStorage:WaitForChild("__PlayerStoreTestSignal", 5)
	if signalRemote then
		signalRemote:FireServer("setCash", 12345)

		-- Wait for the change to propagate
		local startTime = tick()
		while receivedValue == nil and tick() - startTime < 5 do
			task.wait(0.1)
		end

		t:expectEqual(receivedValue, 12345, "received cash update from server")
	else
		t:expect(false, "server signal remote not found")
	end

	disconnect()
end)

t:test("setMany replication is observed atomically", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")

	local cashValue = nil
	local xpSeenByCashListener = nil
	local rootFireCount = 0
	local disconnectCash = clientStore:listen("Resources/Cash", function(value)
		cashValue = value
		xpSeenByCashListener = clientStore:get("Resources/XP")
	end)
	local disconnectRoot = clientStore:listen(function()
		rootFireCount += 1
	end)

	local signalRemote = ReplicatedStorage:WaitForChild("__PlayerStoreTestSignal", 5)
	if signalRemote then
		signalRemote:FireServer("setResources", {
			cash = 24680,
			xp = 13579,
		})

		local startTime = tick()
		while (cashValue == nil or rootFireCount == 0) and tick() - startTime < 5 do
			task.wait(0.1)
		end

		t:expectEqual(cashValue, 24680, "Cash received from batch")
		t:expectEqual(xpSeenByCashListener, 13579, "listener saw final XP from same batch")
		t:expectEqual(rootFireCount, 1, "root listener fired once for batch")
	else
		t:expect(false, "server signal remote not found")
	end

	disconnectCash()
	disconnectRoot()
end)

t:test("bind fires immediately with current value", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")

	local receivedValue = nil
	local disconnect = clientStore:bind("SelectedSlot", function(value)
		receivedValue = value
	end)

	task.wait()
	t:expectNotNil(receivedValue, "bind fired immediately")
	t:expectEqual(typeof(receivedValue), "string", "received a string")

	disconnect()
end)

t:test("root listen fires on any change", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")

	local fireCount = 0
	local disconnect = clientStore:listen(function()
		fireCount += 1
	end)

	local signalRemote = ReplicatedStorage:WaitForChild("__PlayerStoreTestSignal", 5)
	if signalRemote then
		signalRemote:FireServer("setXP", 100)

		local startTime = tick()
		while fireCount == 0 and tick() - startTime < 5 do
			task.wait(0.1)
		end

		t:expect(fireCount > 0, "root listener fired")
	else
		t:expect(false, "server signal remote not found")
	end

	disconnect()
end)

t:test("a predicted spend shows at once and settles without a flicker", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")
	local signalRemote = ReplicatedStorage:WaitForChild("__PlayerStoreTestSignal", 5)
	t:expectNotNil(signalRemote, "server signal remote found")

	signalRemote:FireServer("setCash", 100)
	local startTime = tick()
	while clientStore:get("Resources/Cash") ~= 100 and tick() - startTime < 5 do
		task.wait(0.1)
	end
	t:expectEqual(clientStore:get("Resources/Cash"), 100, "starting balance")

	local seen = {}
	local disconnect = clientStore:listen("Resources/Cash", function(value)
		table.insert(seen, value)
	end)
	local guess = clientStore:predict(function(data)
		return { { path = "Resources/Cash", value = data.Resources.Cash - 10 } }
	end)
	t:expect(guess:isPending(), "guess is pending")
	t:expectEqual(clientStore:get("Resources/Cash"), 90, "shown before the server answered")

	signalRemote:FireServer("spend", { id = guess.id, amount = 10 })
	startTime = tick()
	while guess:isPending() and tick() - startTime < 4 do
		task.wait(0.1)
	end
	t:expect(not guess:isPending(), "server settled the guess")
	t:expectEqual(clientStore:get("Resources/Cash"), 90, "real balance shown")
	t:expectEqual(#seen, 1, "listener fired for the guess alone")
	t:expectEqual(seen[1], 90)

	disconnect()
end)

t:test("a refused prediction is taken back", function()
	t:expect(clientStore:waitUntilLoaded(), "initial snapshot received")
	local signalRemote = ReplicatedStorage:WaitForChild("__PlayerStoreTestSignal", 5)
	t:expectNotNil(signalRemote, "server signal remote found")

	local before = clientStore:get("Resources/Cash")
	local guess = clientStore:predict(function(data)
		return { { path = "Resources/Cash", value = data.Resources.Cash + 1000 } }
	end)
	t:expectEqual(clientStore:get("Resources/Cash"), before + 1000, "guess shown")

	signalRemote:FireServer("refuse", guess.id)
	local startTime = tick()
	while guess:isPending() and tick() - startTime < 4 do
		task.wait(0.1)
	end
	t:expect(not guess:isPending(), "server refused the guess")
	t:expectEqual(clientStore:get("Resources/Cash"), before, "back to the real balance")
end)

local _, failed = t:run()
clientStore:Destroy()
assert(failed == 0, "ClientStore integration failed")
