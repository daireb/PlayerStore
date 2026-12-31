-- Client guesses and the server's answers to them, over the real stores and copied, queued remote messages.
return function(Runtime, TestRunner)
	local task = require("@lune/task")
	local t = TestRunner.new("Client prediction")

	--- The client is loaded, holding 100 gems. `seen` lists every value a Gems listener was given.
	local function setup()
		local world = Runtime.new()
		local library = world.load(world.root)
		local schema = library.schema {
			Gems = 0,
			Hull = "Starter",
			Inventory = library.map {} :: { [string]: number },
			Settings = { Music = true, Volume = 5 },
			Receipts = library.private(library.map {}),
		}
		world.saved = {
			Gems = 100,
			Hull = "Starter",
			Inventory = { Shield = 1 },
			Settings = { Music = true, Volume = 5 },
			Receipts = {},
			_DataVersion = 0,
		}
		local player = world:player(1)
		local server = library.createServerStore {
			schema = schema,
			storeId = "PredictionTest",
			profileStore = world.ProfileStore,
		}
		t:expect(server:loadAsync(player), "profile loaded")
		local client =
			world:loader(player)(world.root).createClientStore { schema = schema, storeId = "PredictionTest" }
		world:flush()
		t:expect(client:isLoaded(), "client loaded")
		local seen = {}
		client:listen("Gems", function(value)
			table.insert(seen, value)
		end)
		return world, player, server, client, seen
	end

	local function spend(amount)
		return function(data)
			if data.Gems < amount then
				return nil
			end
			return { { path = "Gems", value = data.Gems - amount } }
		end
	end

	local function list(values)
		return table.concat(values, ",")
	end

	t:test("a guess shows at once and a right one settles without a flicker", function()
		local world, player, server, client, seen = setup()
		local inventoryAtGuess
		client:listen("Inventory/Sword", function()
			inventoryAtGuess = client:get("Gems")
		end)
		local guess = client:predict(function(data)
			return {
				{ path = "Gems", value = data.Gems - 10 },
				{ path = "Inventory/Sword", value = 1 },
			}
		end)
		t:expect(guess:isPending(), "guess is pending")
		t:expectEqual(client:get("Gems"), 90, "shown before the server answered")
		t:expectEqual(client:get("Inventory/Sword"), 1, "second path shown too")
		t:expectEqual(inventoryAtGuess, 90, "every listener saw the whole guess")
		t:expectEqual(server:getData(player).Gems, 100, "server untouched by the guess")

		local messagesBefore = #world.messages
		server:settle(player, guess.id, function()
			t:expect(server:trySetMany(player, {
				{ path = "Gems", value = 90 },
				{ path = "Inventory/Sword", value = 1 },
			}))
		end)
		t:expectEqual(#world.messages, messagesBefore + 1, "writes and answer share one message")
		world:flush()
		t:expect(not guess:isPending(), "guess settled")
		t:expectEqual(client:get("Gems"), 90, "real value shown")
		t:expectEqual(list(seen), "90", "the listener fired for the guess alone")
		t:expectEqual(#world.warnings, 0, "nothing warned")
		client:Destroy()
		server:Destroy()
	end)

	t:test("a server write under a pending guess shows at once, with the guess over it", function()
		local world, player, server, client, seen = setup()
		local guess = client:predict(spend(10))
		t:expect(server:trySet(player, "Gems", 105), "an unrelated grant")
		world:flush()
		t:expectEqual(client:get("Gems"), 95, "grant shown under the guess")
		t:expect(guess:isPending(), "guess still pending")
		server:settle(player, guess.id, function()
			server:trySet(player, "Gems", server:getData(player).Gems - 10)
		end)
		world:flush()
		t:expectEqual(client:get("Gems"), 95, "settled on the same value")
		t:expectEqual(list(seen), "90,95", "no value was counted twice or shown late")
		client:Destroy()
		server:Destroy()
	end)

	t:test("a refusal is an answer with no writes", function()
		local world, player, server, client, seen = setup()
		local guess = client:predict(spend(10))
		server:settle(player, guess.id)
		world:flush()
		t:expect(not guess:isPending(), "guess ended")
		t:expectEqual(client:get("Gems"), 100, "back to the real value")
		t:expectEqual(list(seen), "90,100")
		client:Destroy()
		server:Destroy()
	end)

	t:test("an answer that differs from the guess replaces it in one step", function()
		local world, player, server, client, seen = setup()
		local guess = client:predict(spend(10))
		server:settle(player, guess.id, function()
			server:trySet(player, "Gems", 80)
		end)
		world:flush()
		t:expectEqual(client:get("Gems"), 80)
		t:expectEqual(list(seen), "90,80", "never showed 100 or 70")
		client:Destroy()
		server:Destroy()
	end)

	t:test("several guesses replay in order and settle in any order", function()
		local world, player, server, client, seen = setup()
		local first = client:predict(spend(10))
		local second = client:predict(spend(30))
		local third = client:predict(function()
			return { { path = "Hull", value = "Steel" } }
		end)
		t:expectEqual(client:get("Gems"), 60, "both spends shown")
		t:expectEqual(client:get("Hull"), "Steel")

		server:settle(player, second.id, function()
			server:trySet(player, "Gems", 70)
		end)
		world:flush()
		t:expect(first:isPending() and not second:isPending() and third:isPending(), "only the second ended")
		t:expectEqual(client:get("Gems"), 60, "first guess replayed over the answer")

		server:settle(player, first.id, function()
			server:trySet(player, "Gems", 60)
		end)
		server:settle(player, third.id)
		world:flush()
		t:expectEqual(client:get("Gems"), 60)
		t:expectEqual(client:get("Hull"), "Starter", "refused guess taken back")
		t:expectEqual(list(seen), "90,60", "settling changed nothing shown")
		client:Destroy()
		server:Destroy()
	end)

	t:test("a rule that refuses is not kept, and one that stops holding shows nothing", function()
		local world, player, server, client, seen = setup()
		local refused = client:predict(spend(500))
		t:expect(not refused:isPending(), "refused guess is not pending")
		t:expectEqual(client:get("Gems"), 100)

		local guess = client:predict(spend(60))
		t:expectEqual(client:get("Gems"), 40)
		t:expect(server:trySet(player, "Gems", 50), "server spends first")
		world:flush()
		t:expectEqual(client:get("Gems"), 50, "the guess no longer applies")
		t:expect(guess:isPending(), "but waits for its answer")
		t:expect(server:trySet(player, "Gems", 75))
		world:flush()
		t:expectEqual(client:get("Gems"), 15, "and applies again when it can")
		server:settle(player, guess.id)
		world:flush()
		t:expectEqual(client:get("Gems"), 75)
		t:expectEqual(list(seen), "40,50,15,75")
		t:expectEqual(#world.warnings, 0, "a refusal is not a fault")
		client:Destroy()
		server:Destroy()
	end)

	t:test("an unanswered guess is dropped with a warning, and a late answer is harmless", function()
		local world, player, server, client, seen = setup()
		local guess = client:predict(spend(10), { timeout = 0.05 })
		task.wait(0.15)
		t:expect(not guess:isPending(), "timed out")
		t:expectEqual(client:get("Gems"), 100)
		t:expectEqual(#world.warnings, 1, "the timeout is logged")
		server:settle(player, guess.id, function()
			server:trySet(player, "Gems", 90)
		end)
		world:flush()
		t:expectEqual(client:get("Gems"), 90, "late answer's write still applies")
		t:expectEqual(list(seen), "90,100,90")
		t:expectError(function()
			client:predict(spend(1), { timeout = 0 })
		end, "timeout must be positive")
		t:expectError(function()
			client:predict(spend(1), { timeout = math.huge })
		end, "timeout must be finite")
		client:Destroy()
		server:Destroy()
	end)

	t:test("cancel takes a guess back, once", function()
		local world, player, server, client, seen = setup()
		local kept = client:predict(spend(10))
		local guess = client:predict(spend(5))
		guess:cancel()
		guess:cancel()
		t:expect(not guess:isPending())
		t:expectEqual(client:get("Gems"), 90, "the other guess stays")
		kept:cancel()
		t:expectEqual(list(seen), "90,85,90,100")
		-- With no guess left, deltas edit the data in place again.
		t:expect(server:trySet(player, "Gems", 7))
		world:flush()
		t:expectEqual(client:get("Gems"), 7)
		task.wait(0.01)
		t:expectEqual(#world.warnings, 0, "cancelled guesses never time out")
		client:Destroy()
		server:Destroy()
	end)

	t:test("an answer gathers every write, however they overlap, and omits private ones", function()
		local world, player, server, client = setup()
		local guess = client:predict(function(data)
			return {
				{ path = "Gems", value = data.Gems - 10 },
				{ path = "Receipts/Order1", value = true },
				{ path = "Inventory/Sword", value = 1 },
			}
		end)
		t:expectNil(client:get("Receipts"), "a shared rule's private write is skipped")
		t:expectEqual(client:get("Inventory/Sword"), 1)
		local messagesBefore = #world.messages
		local result = server:settle(player, guess.id, function()
			t:expect(server:trySet(player, "Gems", 95))
			t:expect(server:trySet(player, "Gems", 90))
			t:expect(server:trySet(player, "Receipts/Order1", true))
			t:expect(server:trySet(player, "Inventory/Sword", 1))
			t:expect(server:trySet(player, "Inventory", { Sword = 1, Shield = 1 }))
			t:expect(server:trySet(player, "Inventory/Bow", 2))
			t:expect(server:trySetMany(player, { { path = "Settings/Volume", value = 9 } }))
			return "bought"
		end)
		t:expectEqual(result, "bought", "callback result returned")
		t:expectEqual(#world.messages, messagesBefore + 1, "one message")
		local message = world.messages[#world.messages]
		t:expectEqual(#message.args[1], 3, "one write per disjoint path")
		t:expectEqual(message.args[2][1], guess.id, "the id travels with them")
		world:flush()
		t:expectEqual(client:get("Gems"), 90)
		t:expectEqual(client:get("Inventory/Bow"), 2)
		t:expectEqual(client:get("Inventory/Shield"), 1)
		t:expectEqual(client:get("Settings/Volume"), 9)
		t:expectNil(client:get("Receipts"))
		client:Destroy()
		server:Destroy()
	end)

	t:test("an overlapping answer applies when its guess has already gone", function()
		local world, player, server, client = setup()
		local guess = client:predict(spend(10))
		guess:cancel()
		server:settle(player, guess.id, function()
			server:trySet(player, "Inventory/Sword", 1)
			server:trySet(player, "Inventory/Sword", 2)
		end)
		world:flush()
		t:expectEqual(client:get("Inventory/Sword"), 2)
		client:Destroy()
		server:Destroy()
	end)

	t:test("settle without a usable id leaves writes replicating as before", function()
		local world, player, server, client = setup()
		local ids = table.pack(nil, "7", 0 / 0, math.huge, {})
		for index = 1, ids.n do
			local id = ids[index]
			local messagesBefore = #world.messages
			local gems = server:getData(player).Gems
			local result = server:settle(player, id, function()
				server:trySet(player, "Gems", gems + 1)
				server:trySet(player, "Hull", "Steel")
				return gems
			end)
			t:expectEqual(result, gems)
			t:expectEqual(#world.messages, messagesBefore + 2, "two ordinary deltas")
			t:expectEqual(world.messages[#world.messages].args[1], "Hull")
		end
		server:settle(player, nil)
		world:flush()
		t:expectEqual(client:get("Gems"), 105)
		client:Destroy()
		server:Destroy()
	end)

	t:test("a settle callback that errors or yields still answers", function()
		local world, player, server, client = setup()
		local guess = client:predict(spend(10))
		local ok, message = pcall(server.settle, server, player, guess.id, function()
			server:trySet(player, "Hull", "Steel")
			error("handler broke", 0)
		end)
		t:expect(not ok, "error raised again")
		t:expect(string.find(tostring(message), "handler broke", 1, true) ~= nil, "with its message")
		world:flush()
		t:expect(not guess:isPending(), "answered despite the error")
		t:expectEqual(client:get("Hull"), "Steel", "writes before the error arrived")
		t:expectEqual(client:get("Gems"), 100)

		local second = client:predict(spend(10))
		server:settle(player, second.id, function()
			server:trySet(player, "Gems", 90)
			task.wait()
			server:trySet(player, "Gems", 80)
		end)
		t:expectEqual(#world.warnings, 1, "the yield is logged")
		world:flush()
		t:expect(not second:isPending(), "answered at the yield")
		t:expectEqual(client:get("Gems"), 90)
		task.wait(0.05)
		world:flush()
		t:expectEqual(client:get("Gems"), 80, "the later write replicates on its own")
		client:Destroy()
		server:Destroy()
	end)

	t:test("nested settles share one answer", function()
		local world, player, server, client = setup()
		local first = client:predict(spend(10))
		local second = client:predict(spend(5))
		local messagesBefore = #world.messages
		server:settle(player, first.id, function()
			server:trySet(player, "Gems", 90)
			server:settle(player, second.id, function()
				server:trySet(player, "Gems", 85)
			end)
		end)
		t:expectEqual(#world.messages, messagesBefore + 1)
		world:flush()
		t:expect(not first:isPending() and not second:isPending())
		t:expectEqual(client:get("Gems"), 85)
		client:Destroy()
		server:Destroy()
	end)

	t:test("a guess the server would refuse shows nothing and is logged", function()
		local world, _player, server, client, seen = setup()
		local rules = {
			function()
				return { { path = "Gems", value = "ten" } }
			end,
			function()
				return { { path = "Missing/Field", value = 1 } }
			end,
			function()
				return { { path = "Settings", value = {} }, { path = "Settings/Music", value = false } }
			end,
			function()
				error("rule broke")
			end,
			function()
				task.wait()
				return {}
			end,
			function()
				return "Gems" :: any
			end,
		}
		for index, rule in rules do
			local guess = client:predict(rule)
			t:expect(not guess:isPending(), `rule {index} is not kept`)
			t:expectEqual(#world.warnings, index, `rule {index} is logged`)
		end
		t:expectEqual(client:get("Gems"), 100)
		t:expectEqual(client:get("Settings/Music"), true, "a failed guess leaves no partial write")
		t:expectEqual(#seen, 0, "listeners heard nothing")
		t:expectError(function()
			client:predict(nil :: any)
		end, "rule must be a function")
		client:Destroy()
		server:Destroy()
	end)

	t:test("guesses leave the public root and untouched tables alone", function()
		local world, player, server, client = setup()
		local root = client:get()
		local settings = client:get("Settings")
		local guess = client:predict(function()
			return { { path = "Inventory", value = { Sword = 3 } } }
		end)
		t:expect(client:get() == root, "root identity kept")
		t:expect(client:get("Settings") == settings, "untouched branch shared")
		t:expectEqual(root.Inventory.Sword, 3)
		t:expectNil(root.Inventory.Shield, "whole map replaced in the guess")
		local inventorySeen, shieldSeen = 0, 0
		client:listen("Inventory", function()
			inventorySeen += 1
		end)
		client:listen("Inventory/Shield", function()
			shieldSeen += 1
		end)
		t:expect(server:trySet(player, "Settings/Volume", 8))
		world:flush()
		t:expectEqual(client:get("Settings/Volume"), 8)
		t:expectEqual(inventorySeen, 0, "an unrelated write does not announce the guessed path")
		guess:cancel()
		t:expectEqual(client:get("Inventory/Shield"), 1, "real map back")
		t:expectEqual(inventorySeen, 1)
		t:expectEqual(shieldSeen, 1, "listeners below the guessed path hear it go")
		t:expect(client:get() == root)
		client:Destroy()
		server:Destroy()
	end)

	t:test("a guess made before the snapshot is not kept, and a snapshot under one replays it", function()
		local world = Runtime.new()
		local library = world.load(world.root)
		local schema = library.schema { Gems = 0, Inventory = library.map {} }
		world.saved = { Gems = 100, Inventory = { Shield = 1 }, _DataVersion = 0 }
		local player = world:player(1)
		local server =
			library.createServerStore { schema = schema, storeId = "PredictionTest", profileStore = world.ProfileStore }
		local client =
			world:loader(player)(world.root).createClientStore { schema = schema, storeId = "PredictionTest" }
		local early = client:predict(spend(0))
		t:expect(not early:isPending(), "not loaded yet")
		t:expect(server:loadAsync(player))
		world:flush()
		t:expectEqual(client:get("Gems"), 100)

		local guess = client:predict(spend(10))
		t:expect(guess.id ~= early.id, "ids are not reused")
		server._remoteEvent:FireClient(player, "", { Gems = 50 })
		world:flush()
		t:expectEqual(client:get("Gems"), 40, "guess replayed over the snapshot")
		t:expectNil(client:get("Inventory"), "root absent from the snapshot removed")
		guess:cancel()
		t:expectEqual(client:get("Gems"), 50)
		client:Destroy()
		t:expect(not guess:isPending())
		server:Destroy()
	end)

	t:test("destroying the client store ends its guesses", function()
		local world, _player, server, client = setup()
		local guess = client:predict(spend(10), { timeout = 0.02 })
		client:Destroy()
		t:expect(not guess:isPending())
		guess:cancel()
		task.wait(0.06)
		t:expectEqual(#world.warnings, 0, "no timeout after Destroy")
		t:expectError(function()
			client:predict(spend(1))
		end, "destroyed store rejects predict")
		server:Destroy()
	end)

	t:run()
end
