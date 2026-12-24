--[[
  SHOPKEEPER'S DEBT
  Works on Repentance and Repentance+. No other mods needed.

  * Keep pushing into a shop item you can't afford to borrow it.
  * What you owe goes on your tab. The tab grows every floor.
  * Push into any shopkeeper to pay it back.
  * The deeper your debt, the nastier shopkeepers get.
  * Owe too much and the Debt Collector hunts you from room to room.

  Every balance number is in CONFIG just below. Change them freely.
]]

local mod = RegisterMod("Shopkeeper's Debt", 1)
local json = require("json")

local CONFIG = {
  -- Borrowing (30 frames = 1 second)
  BORROW_FRAMES = 30,      -- how long to push into an item before the loan is signed
  MAX_DEBT = 99,
  INTEREST = 0.15,         -- added to your debt every new floor (rounded up)

  -- Paying back
  REPAY_START_FRAMES = 12, -- how long to touch a shopkeeper before he takes coins
  REPAY_EVERY_FRAMES = 3,  -- then one coin every this many frames
  MURDER_FINE = 5,         -- added if a shopkeeper dies while you owe money

  -- Debt needed for each level of hostility
  TIER_ANNOYED = 1,        -- they glare and twitch
  TIER_ANGRY = 15,         -- they throw coins at you
  TIER_FURIOUS = 30,       -- spread shots, and thugs wait in the shop
  TIER_DEFAULT = 45,       -- no more credit, and the Debt Collector is sent

  -- Debt Collector
  ROOMS_BEFORE_ARRIVAL = 3,
  ARRIVAL_DELAY = 50,      -- frames after entering a room before he shows up
  ESCAPE_FEE = 1,          -- added each time you run from him
  COINS_SEIZED = 5,        -- coins he takes when he hurts you (they pay off debt)
  -- Frames he walks between attacks: healthy / below 60% / below 25% health
  ATTACK_GAP = { 20, 11, 5 },
  HP_PER_DEFEAT = 0.5,     -- 50% more health for each time you already beat him
}

local game = Game()
local sfx = SFXManager()
local music = MusicManager()

local COLLECTOR = Isaac.GetEntityTypeByName("Debt Collector")
local COLLECTOR_VARIANT = Isaac.GetEntityVariantByName("Debt Collector")

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

-- Saved with the run
local state
-- Copy of `state` from when the current room was entered (for Glowing Hour Glass)
local roomSnapshot
-- False between runs, so nothing leaks from one run into the next
local runActive = false

-- Not saved: only matters inside the current room
local contact      -- shop item being pushed into
local pendingLoan  -- coins handed over, waiting to see if the sale went through
local repay = { frames = 0, last = -100 }
local toast = { text = "", untilFrame = -1 }
local keeperShots = {}
local roomFrames = 0
local collectorHere = false
local lastSeizure = -100

local function newState()
  return {
    debt = 0,
    defeats = 0,
    thugsSentThisFloor = false,
    hunting = false,
    roomsLeft = 0,
    collectorHP = -1, -- -1 means full health
  }
end

local function copyState(s)
  local c = {}
  for k, v in pairs(s) do c[k] = v end
  return c
end

state = newState()
roomSnapshot = newState()

local function save()
  mod:SaveData(json.encode(state))
end

local function load()
  local fresh = newState()
  if mod:HasData() then
    local ok, data = pcall(json.decode, mod:LoadData())
    if ok and type(data) == "table" then
      for k, default in pairs(fresh) do
        if type(data[k]) == type(default) then fresh[k] = data[k] end
      end
    end
  end
  return fresh
end

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function say(text, frames)
  toast.text = text
  toast.untilFrame = game:GetFrameCount() + (frames or 75)
end

local function announce(title, subtitle)
  game:GetHUD():ShowItemText(title, subtitle, false)
end

-- 0 = clean, 1 = annoyed, 2 = angry, 3 = furious, 4 = defaulted
local function getTier()
  if state.debt >= CONFIG.TIER_DEFAULT then return 4 end
  if state.debt >= CONFIG.TIER_FURIOUS then return 3 end
  if state.debt >= CONFIG.TIER_ANGRY then return 2 end
  if state.debt >= CONFIG.TIER_ANNOYED then return 1 end
  return 0
end

local function forEachPlayer(fn)
  for i = 0, game:GetNumPlayers() - 1 do
    local player = Isaac.GetPlayer(i)
    if player and player.Variant == 0 and not player:IsDead() and not player:IsCoopGhost() then
      fn(player)
    end
  end
end

local function nearestPlayer(pos)
  local best, bestDist
  forEachPlayer(function(player)
    local dist = player.Position:Distance(pos)
    if not bestDist or dist < bestDist then best, bestDist = player, dist end
  end)
  return best, bestDist
end

local function findCollector()
  if COLLECTOR <= 0 then return nil end
  for _, e in ipairs(Isaac.FindByType(COLLECTOR, COLLECTOR_VARIANT)) do
    if not e:IsDead() then return e:ToNPC() end
  end
  return nil
end

local function throwCoin(source, velocity)
  local e = Isaac.Spawn(EntityType.ENTITY_PROJECTILE, ProjectileVariant.PROJECTILE_COIN, 0,
    source.Position, velocity, source)
  local projectile = e:ToProjectile()
  if projectile then
    projectile.FallingSpeed = 0
    projectile.FallingAccel = -0.06 -- stay in the air long enough to cross the room
  end
end

local function throwSpread(source, target, count, spreadDegrees, speed)
  local aim = target - source.Position
  if aim:Length() < 1 then aim = Vector(0, 1) end
  aim = aim:Resized(speed)
  for i = 1, count do
    local offset = (i - (count + 1) / 2) * spreadDegrees
    throwCoin(source, aim:Rotated(offset))
  end
end

local function throwRing(source, count, speed, startAngle)
  for i = 0, count - 1 do
    throwCoin(source, Vector(speed, 0):Rotated(startAngle + i * 360 / count))
  end
end

--------------------------------------------------------------------------------
-- Debt
--------------------------------------------------------------------------------

local TIER_LINES = {
  [1] = "It's on your tab.",
  [2] = "The shopkeepers want their money.",
  [3] = "The shopkeepers are furious.",
}

local function startHunt()
  if state.hunting then return end
  state.hunting = true
  state.roomsLeft = CONFIG.ROOMS_BEFORE_ARRIVAL
  state.collectorHP = -1
  announce("FINAL NOTICE", "The Debt Collector is coming")
  sfx:Play(SoundEffect.SOUND_THUMBS_DOWN, 1, 0, false, 0.7)
end

local function endHunt()
  state.hunting = false
  state.roomsLeft = 0
  state.collectorHP = -1
end

local function stopCollectorMusic()
  if collectorHere then
    collectorHere = false
    game:GetRoom():PlayMusic()
  end
end

local function dismissCollector()
  local npc = findCollector()
  if npc then
    Isaac.Spawn(EntityType.ENTITY_EFFECT, EffectVariant.POOF01, 0, npc.Position, Vector(0, 0), nil)
    npc:Remove()
  end
  stopCollectorMusic()
  endHunt()
end

local function addDebt(amount)
  local before = getTier()
  state.debt = math.min(CONFIG.MAX_DEBT, state.debt + amount)
  local after = getTier()
  if after == 4 then
    startHunt()
  elseif after > before then
    say(TIER_LINES[after], 90)
  end
end

local function payDebt(amount)
  state.debt = math.max(0, state.debt - amount)
  if state.debt == 0 then
    dismissCollector()
    say("Paid in full. Pleasure doing business.", 90)
    sfx:Play(SoundEffect.SOUND_THUMBSUP, 1, 0, false, 1)
  elseif state.hunting and state.debt < CONFIG.TIER_DEFAULT and not findCollector() then
    -- He can be called off, but not once he is already in the room with you
    endHunt()
    say("The Debt Collector has been called off.", 90)
  end
end

--------------------------------------------------------------------------------
-- Borrowing
--
-- The mod lends the exact price for a moment and lets the game run its own
-- purchase, so restocks, sales, active item swaps and other mods all behave as
-- they normally would. If the game refuses the sale (for example a heart at
-- full health) the coins are taken straight back.
--------------------------------------------------------------------------------

local function isTooExpensive(pickup, player)
  return game:GetRoom():GetType() == RoomType.ROOM_SHOP
    and pickup.Price > 0
    and player:GetNumCoins() < pickup.Price
end

local function settleLoan(cancelNow)
  local loan = pendingLoan
  if not loan then return end
  local player = loan.player
  if player:GetNumCoins() < loan.coinsAfterLoan then
    pendingLoan = nil
    contact = nil
    sfx:Play(SoundEffect.SOUND_CASH_REGISTER, 1, 0, false, 1)
    say("Borrowed " .. loan.amount .. " coins", 60)
    addDebt(loan.amount)
  elseif cancelNow or game:GetFrameCount() - loan.frame >= 3 then
    pendingLoan = nil
    contact = nil
    player:AddCoins(-loan.amount)
  end
end

function mod:onPickupCollision(pickup, collider)
  if not runActive or pendingLoan then return nil end
  local player = collider:ToPlayer()
  if not player or player.Variant ~= 0 or not isTooExpensive(pickup, player) then return nil end

  local now = game:GetFrameCount()
  if not contact or contact.seed ~= pickup.InitSeed then
    contact = { seed = pickup.InitSeed, frames = 0, pickup = pickup }
  end
  contact.last = now
  contact.refused = getTier() == 4

  if contact.frames >= CONFIG.BORROW_FRAMES and not contact.refused then
    local before = player:GetNumCoins()
    player:AddCoins(pickup.Price)
    local lent = player:GetNumCoins() - before -- the game caps how many coins you can hold
    if lent > 0 then
      pendingLoan = {
        player = player, amount = lent, coinsAfterLoan = before + lent, frame = now,
      }
    end
  end
  return nil
end
mod:AddCallback(ModCallbacks.MC_PRE_PICKUP_COLLISION, mod.onPickupCollision)

local function updateBorrowing()
  settleLoan(false)
  if contact and not pendingLoan then
    -- Contact flickers while you are being pushed back, so allow short gaps
    if game:GetFrameCount() - contact.last <= 8 and contact.pickup:Exists() then
      contact.frames = contact.frames + 1
    else
      contact = nil
    end
  end
end

--------------------------------------------------------------------------------
-- Shopkeepers: repayment and hostility
--------------------------------------------------------------------------------

local function livingShopkeepers()
  local list = {}
  for _, e in ipairs(Isaac.FindByType(EntityType.ENTITY_SHOPKEEPER)) do
    if not e:IsDead() then list[#list + 1] = e end
  end
  return list
end

local function updateRepayment(keepers)
  local payer
  if state.debt > 0 and not pendingLoan then
    forEachPlayer(function(player)
      if payer or player:GetNumCoins() <= 0 then return end
      for _, keeper in ipairs(keepers) do
        if player.Position:Distance(keeper.Position) <= player.Size + keeper.Size + 8 then
          payer = player
          return
        end
      end
    end)
  end

  if not payer then
    repay.frames = 0
    return
  end
  repay.frames = repay.frames + 1
  repay.last = game:GetFrameCount()
  if repay.frames >= CONFIG.REPAY_START_FRAMES
    and repay.frames % CONFIG.REPAY_EVERY_FRAMES == 0 then
    payer:AddCoins(-1)
    sfx:Play(SoundEffect.SOUND_COIN_INSERT, 0.7, 0, false, 1)
    payDebt(1)
  end
end

local SHOT_WARNING = 20
-- [tier] = frames between shots, coins per shot
local KEEPER_ATTACKS = {
  [2] = { every = 110, coins = 1 },
  [3] = { every = 85, coins = 3 },
  [4] = { every = 65, coins = 5 },
}

local function updateHostility(keepers)
  local tier = getTier()
  if tier == 0 then return end
  local now = game:GetFrameCount()

  for index, keeper in ipairs(keepers) do
    -- They twitch more the more you owe
    if now % math.max(4, 40 - tier * 9) == index % 4 then
      keeper.SpriteOffset = Vector(math.random(-tier, tier) * 0.5, 0)
    end

    local attack = KEEPER_ATTACKS[tier]
    if attack then
      -- A shopkeeper won't shoot a customer who is paying
      local paying = now - repay.last < 30
      local wait = keeperShots[keeper.InitSeed] or (attack.every * 0.6 + index * 15)
      if paying then
        wait = math.max(wait, SHOT_WARNING + 10)
      else
        wait = wait - 1
      end
      if wait > 0 and wait <= SHOT_WARNING then
        keeper:SetColor(Color(1, 0.4, 0.4, 1, 0.35, 0, 0), 3, 1, false, false)
      end
      if wait <= 0 then
        local target = nearestPlayer(keeper.Position)
        if target then
          throwSpread(keeper, target.Position, attack.coins, 16, 6 + tier * 0.6)
          sfx:Play(SoundEffect.SOUND_PENNYDROP, 1, 0, false, 0.8)
        end
        wait = attack.every
      end
      keeperShots[keeper.InitSeed] = wait
    end
  end
end

local function sendThugs()
  local room = game:GetRoom()
  state.thugsSentThisFloor = true
  local player = Isaac.GetPlayer(0)
  local sent = 0
  for _, side in ipairs({ Vector(-120, 40), Vector(120, 40), Vector(-120, -40), Vector(120, -40) }) do
    local pos = room:FindFreePickupSpawnPosition(room:GetCenterPos() + side, 0, true)
    if sent < 2 and pos:Distance(player.Position) > 90 then
      local npc = Isaac.Spawn(EntityType.ENTITY_KEEPER, 0, 0, pos, Vector(0, 0), nil):ToNPC()
      if npc then npc.CanShutDoors = false end
      sent = sent + 1
    end
  end
  say("They called in some muscle.", 90)
end

function mod:onShopkeeperKilled()
  if runActive and state.debt > 0 then
    addDebt(CONFIG.MURDER_FINE)
    say("Damages: +" .. CONFIG.MURDER_FINE .. " debt", 75)
  end
end
mod:AddCallback(ModCallbacks.MC_POST_ENTITY_KILL, mod.onShopkeeperKilled, EntityType.ENTITY_SHOPKEEPER)

--------------------------------------------------------------------------------
-- The hunt
--------------------------------------------------------------------------------

local HUNT_ROOMS = {
  [RoomType.ROOM_DEFAULT] = true,
  [RoomType.ROOM_SHOP] = true,
  [RoomType.ROOM_TREASURE] = true,
  [RoomType.ROOM_ARCADE] = true,
  [RoomType.ROOM_LIBRARY] = true,
}

-- He only walks into cleared rooms, so you never fight him and a full room at once
local function canArriveHere()
  local room = game:GetRoom()
  local roomType = room:GetType()
  if not HUNT_ROOMS[roomType] or not room:IsClear() or room:GetAliveEnemiesCount() > 0 then
    return false
  end
  -- The main Greed Mode arena runs on waves, so leave it alone
  return not (game:IsGreedMode() and roomType == RoomType.ROOM_DEFAULT)
end

local function arrivalPosition()
  local room = game:GetRoom()
  local center = room:GetCenterPos()
  local best, bestDist = center, -1
  for _, offset in ipairs({ Vector(0, 0), Vector(-160, 0), Vector(160, 0), Vector(0, -90), Vector(0, 90) }) do
    local pos = room:GetClampedPosition(center + offset, 40)
    local _, dist = nearestPlayer(pos)
    if dist and dist > bestDist then best, bestDist = pos, dist end
  end
  return best
end

local function spawnCollector()
  if COLLECTOR <= 0 then return end
  local npc = Isaac.Spawn(COLLECTOR, COLLECTOR_VARIANT, 0, arrivalPosition(), Vector(0, 0), nil):ToNPC()
  if not npc then return end
  npc.CanShutDoors = false -- you may always run, but he will follow
  npc.MaxHitPoints = npc.MaxHitPoints * (1 + CONFIG.HP_PER_DEFEAT * state.defeats)
  if state.collectorHP > 0 then
    npc.HitPoints = math.min(state.collectorHP, npc.MaxHitPoints)
  else
    npc.HitPoints = npc.MaxHitPoints
    announce("THE DEBT COLLECTOR", "You owe " .. state.debt .. " coins")
  end
  state.collectorHP = npc.HitPoints
  collectorHere = true
  music:Crossfade(Music.MUSIC_BOSS)
  sfx:Play(SoundEffect.SOUND_MONSTER_ROAR_1, 1, 0, false, 0.8)
  game:ShakeScreen(10)
end

local function updateHunt()
  if state.hunting and state.roomsLeft <= 0 and not collectorHere
    and roomFrames >= CONFIG.ARRIVAL_DELAY and canArriveHere() then
    spawnCollector()
  end
end

--------------------------------------------------------------------------------
-- The Debt Collector
--------------------------------------------------------------------------------

local function switch(npc, data, name, animation)
  data.move = name
  data.time = 0
  if animation then npc:GetSprite():Play(animation, true) end
end

local function countThugs()
  return #Isaac.FindByType(EntityType.ENTITY_KEEPER)
end

local function chooseAttack(data, enraged)
  local options = { "throw", "stomp", "dash", "spiral" }
  if enraged then
    options[#options + 1] = "dash"
    if countThugs() < 2 then options[#options + 1] = "summon" end
  end
  local pick
  repeat pick = options[math.random(#options)] until pick ~= data.lastAttack
  data.lastAttack = pick
  return pick
end

local MOVES = {}

function MOVES.walk(npc, data, target, enraged)
  local speed = enraged and 3.7 or 3
  local wanted = (target.Position - npc.Position):Resized(speed)
  npc.Velocity = npc.Velocity * 0.88 + wanted * 0.12
  if data.time >= data.walkFor then
    data.walkFor = CONFIG.ATTACK_GAP[data.phase]
    local attack = chooseAttack(data, enraged)
    if attack == "throw" then
      switch(npc, data, "throw", "Throw")
    elseif attack == "stomp" then
      data.jumps = data.phase -- 1, 2 or 3 leaps in a row
      switch(npc, data, "jump", "JumpUp")
    elseif attack == "dash" then
      data.dashes = data.phase + 1
      switch(npc, data, "windup", "DashTell")
    elseif attack == "spiral" then
      data.spinAngle = math.random(0, 359)
      data.spinDirection = math.random(2) == 1 and 1 or -1
      switch(npc, data, "spiral", "Summon")
    else
      switch(npc, data, "summon", "Summon")
    end
  end
end

-- Shakes his briefcase empty: rotating arms of coins with gaps to weave through
function MOVES.spiral(npc, data, _, enraged)
  npc.Velocity = npc.Velocity * 0.7
  local last = enraged and 58 or 46
  if data.time >= 14 and data.time <= last and data.time % 4 == 0 then
    throwRing(npc, enraged and 4 or 3, 6.5, data.spinAngle)
    data.spinAngle = data.spinAngle + 17 * data.spinDirection
    sfx:Play(SoundEffect.SOUND_PENNYDROP, 0.6, 0, false, 1.1)
  end
  if data.time >= last + 6 then switch(npc, data, "walk", "Walk") end
end

-- Throws fans of coins: two, or three when enraged
function MOVES.throw(npc, data, target, enraged)
  npc.Velocity = npc.Velocity * 0.75
  local fire = data.time == 12 or data.time == 20 or (enraged and data.time == 28)
  if fire then
    throwSpread(npc, target.Position, data.time == 20 and 6 or 5, 14, 9)
    sfx:Play(SoundEffect.SOUND_ULTRA_GREED_COIN_DESTROY, 0.7, 0, false, 1.1)
  end
  if data.time >= (enraged and 34 or 26) then switch(npc, data, "walk", "Walk") end
end

-- Leaps out of sight, follows you, pauses, lands
function MOVES.jump(npc, data)
  npc.Velocity = npc.Velocity * 0.6
  if data.time >= 16 then
    npc.EntityCollisionClass = EntityCollisionClass.ENTCOLL_NONE
    switch(npc, data, "air", "Air")
  end
end

function MOVES.air(npc, data, target)
  if data.time < 28 then
    npc.Velocity = (target.Position - npc.Position) * 0.16
  else
    npc.Velocity = Vector(0, 0) -- his shadow stops: move!
  end
  if data.time >= 42 then switch(npc, data, "land", "Land") end
end

function MOVES.land(npc, data, _, enraged)
  npc.Velocity = Vector(0, 0)
  if data.time == 4 then
    npc.EntityCollisionClass = EntityCollisionClass.ENTCOLL_ALL
    throwRing(npc, enraged and 16 or 12, 7.5, math.random(0, 35))
    game:ShakeScreen(12)
    sfx:Play(SoundEffect.SOUND_FORESTBOSS_STOMPS, 1, 0, false, 1)
    Isaac.Spawn(EntityType.ENTITY_EFFECT, EffectVariant.POOF02, 0, npc.Position, Vector(0, 0), npc)
  end
  if data.time >= 14 and data.jumps > 1 then
    data.jumps = data.jumps - 1
    switch(npc, data, "jump", "JumpUp")
  elseif data.time >= 20 then
    switch(npc, data, "walk", "Walk")
  end
end

-- Lowers his briefcase, then charges in a straight line
function MOVES.windup(npc, data, target, enraged)
  npc.Velocity = npc.Velocity * 0.6
  if data.time >= (enraged and 11 or 16) then
    local aim = target.Position - npc.Position
    if aim:Length() < 1 then aim = Vector(1, 0) end
    data.dashVelocity = aim:Resized(enraged and 14 or 12.5)
    sfx:Play(SoundEffect.SOUND_MONSTER_ROAR_0, 0.8, 0, false, 1)
    switch(npc, data, "dash", "Dash")
  end
end

function MOVES.dash(npc, data)
  npc.Velocity = data.dashVelocity
  if data.time >= 18 or (data.time > 3 and npc:CollidesWithGrid()) then
    npc.Velocity = npc.Velocity * 0.3
    data.dashes = data.dashes - 1
    if data.dashes > 0 then
      switch(npc, data, "windup", "DashTell")
    else
      switch(npc, data, "walk", "Walk")
    end
  end
end

function MOVES.summon(npc, data)
  npc.Velocity = npc.Velocity * 0.7
  if data.time == 16 then
    sfx:Play(SoundEffect.SOUND_SUMMONSOUND, 1, 0, false, 1)
    local room = game:GetRoom()
    for _, side in ipairs({ -70, 70 }) do
      local pos = room:FindFreePickupSpawnPosition(npc.Position + Vector(side, 10), 0, true)
      local thug = Isaac.Spawn(EntityType.ENTITY_KEEPER, 0, 0, pos, Vector(0, 0), npc):ToNPC()
      if thug then thug.CanShutDoors = false end
    end
  end
  if data.time >= 32 then switch(npc, data, "walk", "Walk") end
end

function mod:onCollectorUpdate(npc)
  if npc.Variant ~= COLLECTOR_VARIANT or npc:IsDead() then return end
  local data = npc:GetData()
  if not data.move then
    data.walkFor = 25
    npc:AddEntityFlags(EntityFlag.FLAG_NO_KNOCKBACK | EntityFlag.FLAG_NO_PHYSICS_KNOCKBACK)
    switch(npc, data, "walk", "Walk")
  end

  state.collectorHP = npc.HitPoints
  local enraged = npc.HitPoints < npc.MaxHitPoints * 0.6
  data.phase = npc.HitPoints < npc.MaxHitPoints * 0.25 and 3 or enraged and 2 or 1
  if enraged and not data.enraged then
    data.enraged = true
    say("THIS IS YOUR FINAL NOTICE", 60)
    sfx:Play(SoundEffect.SOUND_MONSTER_ROAR_2, 1, 0, false, 0.8)
  end
  if enraged then npc:SetColor(Color(1, 0.75, 0.75, 1, 0.08, 0, 0), 2, 1, false, false) end

  local target = npc:GetPlayerTarget()
  if data.move == "walk" or data.move == "windup" then
    npc.FlipX = target.Position.X < npc.Position.X
  end
  data.time = data.time + 1
  MOVES[data.move](npc, data, target, enraged)
end

local function onCollectorDefeated(npc)
  -- Two callbacks can report the same death. Only the first one counts.
  if not runActive or npc.Variant ~= COLLECTOR_VARIANT or npc:GetData().paidOut then return end
  npc:GetData().paidOut = true
  local room = game:GetRoom()
  local rng = npc:GetDropRNG()

  state.debt = 0
  state.defeats = state.defeats + 1
  endHunt()
  stopCollectorMusic()

  local item = game:GetItemPool():GetCollectible(ItemPoolType.POOL_SHOP, true, rng:Next())
  Isaac.Spawn(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COLLECTIBLE, item,
    room:FindFreePickupSpawnPosition(npc.Position, 0, true), Vector(0, 0), nil)
  for i = 1, 6 do
    Isaac.Spawn(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COIN, CoinSubType.COIN_PENNY,
      npc.Position, Vector(4, 0):Rotated(i * 60), nil)
  end
  announce("DEBT CLEARED", "Nobody left to collect it")
end

function mod:onCollectorKill(entity)
  onCollectorDefeated(entity)
end

if COLLECTOR > 0 then
  mod:AddCallback(ModCallbacks.MC_NPC_UPDATE, mod.onCollectorUpdate, COLLECTOR)
  mod:AddCallback(ModCallbacks.MC_POST_ENTITY_KILL, mod.onCollectorKill, COLLECTOR)
  mod:AddCallback(ModCallbacks.MC_POST_NPC_DEATH, mod.onCollectorKill, COLLECTOR)
else
  Isaac.DebugString("[Shopkeeper's Debt] Boss entity not found. Restart the game after enabling the mod.")
end

-- When he (or a coin he threw) hurts you, he takes some of your money
function mod:onPlayerDamaged(entity, _, flags, source)
  if not runActive or state.debt <= 0 or flags & DamageFlag.DAMAGE_FAKE ~= 0 then return nil end
  if source.Type ~= COLLECTOR and source.SpawnerType ~= COLLECTOR then return nil end
  local player = entity:ToPlayer()
  local now = game:GetFrameCount()
  if not player or now - lastSeizure < 30 then return nil end
  local seized = math.min(CONFIG.COINS_SEIZED, player:GetNumCoins(), state.debt)
  if seized > 0 then
    lastSeizure = now
    player:AddCoins(-seized)
    say("Seized " .. seized .. " coins", 60)
    payDebt(seized)
  end
  return nil
end
if COLLECTOR > 0 then
  mod:AddCallback(ModCallbacks.MC_ENTITY_TAKE_DMG, mod.onPlayerDamaged, EntityType.ENTITY_PLAYER)
end

--------------------------------------------------------------------------------
-- Rooms, floors, runs
--------------------------------------------------------------------------------

local HUNT_LINES = {
  [2] = "You hear a briefcase snap shut...",
  [1] = "Heavy footsteps, getting closer...",
  [0] = "He's here.",
}

local function enterRoom()
  settleLoan(true)
  contact = nil
  keeperShots = {}
  repay.frames = 0
  repay.last = -100
  roomFrames = 0
  roomSnapshot = copyState(state)

  -- Never leave a stale copy of him behind in a room
  local stale = findCollector()
  if stale then stale:Remove() end

  if state.hunting then
    if collectorHere then
      addDebt(CONFIG.ESCAPE_FEE)
      say("You can't outrun your debt. +" .. CONFIG.ESCAPE_FEE, 75)
    elseif state.roomsLeft > 0 then
      state.roomsLeft = state.roomsLeft - 1
      if HUNT_LINES[state.roomsLeft] then say(HUNT_LINES[state.roomsLeft], 90) end
    end
  end
  collectorHere = false

  if game:GetRoom():GetType() == RoomType.ROOM_SHOP then
    if getTier() >= 3 and not state.thugsSentThisFloor and #livingShopkeepers() > 0 then
      sendThugs()
    elseif state.debt > 0 then
      say("You owe " .. state.debt .. ". Touch the shopkeeper to pay.", 90)
    end
  end
end

function mod:onNewRoom()
  if runActive then enterRoom() end
end
mod:AddCallback(ModCallbacks.MC_POST_NEW_ROOM, mod.onNewRoom)

function mod:onNewLevel()
  if not runActive or game:GetFrameCount() == 0 then return end
  state.thugsSentThisFloor = false
  if state.debt > 0 then
    local interest = math.ceil(state.debt * CONFIG.INTEREST)
    addDebt(interest)
    if getTier() < 4 then say("Interest: +" .. interest .. " debt", 90) end
  end
  if state.hunting then state.roomsLeft = math.max(state.roomsLeft, 2) end
  roomSnapshot = copyState(state)
  save()
end
mod:AddCallback(ModCallbacks.MC_POST_NEW_LEVEL, mod.onNewLevel)

function mod:onGameStarted(isContinued)
  pendingLoan = nil
  collectorHere = false
  toast.untilFrame = -1
  lastSeizure = -100
  state = isContinued and load() or newState()
  runActive = true
  -- Don't count reloading a save as walking into a new room
  local roomsLeft = state.roomsLeft
  enterRoom()
  state.roomsLeft = roomsLeft
  save()
end
mod:AddCallback(ModCallbacks.MC_POST_GAME_STARTED, mod.onGameStarted)

function mod:onGameExit(shouldSave)
  if not runActive then return end
  settleLoan(true)
  if not shouldSave then state = newState() end
  save()
  runActive = false
end
mod:AddCallback(ModCallbacks.MC_PRE_GAME_EXIT, mod.onGameExit)

-- Glowing Hour Glass rewinds the room, so rewind the debt too
function mod:onRewind()
  if not runActive then return end
  pendingLoan = nil
  state = copyState(roomSnapshot)
  collectorHere = false
end
mod:AddCallback(ModCallbacks.MC_USE_ITEM, mod.onRewind, CollectibleType.COLLECTIBLE_GLOWING_HOUR_GLASS)

function mod:onUpdate()
  if not runActive then return end
  roomFrames = roomFrames + 1
  updateBorrowing()
  local keepers = livingShopkeepers()
  updateRepayment(keepers)
  updateHostility(keepers)
  updateHunt()
end
mod:AddCallback(ModCallbacks.MC_POST_UPDATE, mod.onUpdate)

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------

local font = Font()
font:Load("font/pftempestasevencondensed.fnt")
local icon = Sprite()
icon:Load("gfx/ui/debt_icon.anm2", true)
icon:Play("Idle", true)

local TIER_COLORS = {
  [1] = KColor(1, 1, 1, 1),
  [2] = KColor(1, 0.9, 0.4, 1),
  [3] = KColor(1, 0.6, 0.25, 1),
  [4] = KColor(1, 0.3, 0.3, 1),
}
local SHADOW = KColor(0, 0, 0, 0.8)

local function drawText(text, x, y, color, centered)
  if centered then x = x - font:GetStringWidth(text) / 2 end
  font:DrawString(text, x + 1, y + 1, SHADOW, 0, false)
  font:DrawString(text, x, y, color, 0, false)
end

local function drawItemPrompt()
  if not contact or pendingLoan or not contact.pickup:Exists() then return end
  local pos = Isaac.WorldToScreen(contact.pickup.Position)
  if contact.refused then
    drawText("No more credit!", pos.X, pos.Y - 48, TIER_COLORS[4], true)
    return
  end
  local filled = math.min(10, math.floor(contact.frames / CONFIG.BORROW_FRAMES * 10))
  drawText("Borrowing " .. contact.pickup.Price .. "...", pos.X, pos.Y - 54, TIER_COLORS[1], true)
  drawText("[" .. string.rep("|", filled) .. string.rep(".", 10 - filled) .. "]",
    pos.X, pos.Y - 44, TIER_COLORS[2], true)
end

function mod:onRender()
  if not runActive or not game:GetHUD():IsVisible() then return end

  if state.debt > 0 then
    local x = 46 + Options.HUDOffset * 20
    local y = 33 + Options.HUDOffset * 12
    icon:Render(Vector(x, y))
    drawText(tostring(state.debt), x + 17, y, TIER_COLORS[getTier()], false)
  end

  if game:IsPaused() then return end
  drawItemPrompt()
  if game:GetFrameCount() < toast.untilFrame then
    drawText(toast.text, Isaac.GetScreenWidth() / 2, Isaac.GetScreenHeight() - 42, TIER_COLORS[2], true)
  end
end
mod:AddCallback(ModCallbacks.MC_POST_RENDER, mod.onRender)

--------------------------------------------------------------------------------
-- Debug console commands, for testing: "debt 50" and "debtcollector"
--------------------------------------------------------------------------------

function mod:onCommand(command, params)
  if not runActive then return end
  if command == "debt" then
    local amount = math.floor(tonumber(params) or 0)
    dismissCollector()
    state.debt = 0
    if amount > 0 then addDebt(amount) end
    return "Debt is now " .. state.debt
  elseif command == "debtcollector" then
    if state.debt < CONFIG.TIER_DEFAULT then
      state.debt = 0
      addDebt(CONFIG.TIER_DEFAULT)
    end
    startHunt()
    state.roomsLeft = 0
    return "He will arrive once this room is clear"
  end
end
mod:AddCallback(ModCallbacks.MC_EXECUTE_CMD, mod.onCommand)
