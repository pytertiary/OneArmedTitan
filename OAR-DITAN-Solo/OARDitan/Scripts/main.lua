-- One-armed robber / DITAN. This mod uses UE4SS's Lua interface only.
-- The external menu supplies numeric preferences, never commands or code.
local base = os.getenv("LOCALAPPDATA")
if not base or base == "" then
    print("[OARDitan] LOCALAPPDATA unavailable\n")
    return
end
local root = base .. "\\OARDitan\\"
local function read()
    local f = io.open(root.."live.ini","r")
    if not f then return nil end
    local t = {}
    for line in f:lines() do
        local k,v = line:match("^(%w+)=([%d%.%+%-eE]+)%s*$")
        if k then t[k] = tonumber(v) end
    end
    f:close()
    -- A busy or partial file isn't a close request. A complete record ends
    -- in timestamp, and an explicit enabled=0 always wins over the cache.
    if not t.timestamp or not t.enabled or not t.protocol then return nil end
    return t
end
local lastRequest,reply,forceStatus=0,"",false
local function status(s)
    local f = io.open(root.."status.txt","w")
    if f then f:write(s..reply.."\nprotocol=9"); f:close() end
end
local function valid(o)
    if not o then return false end
    local ok,live=pcall(function() return o:IsValid() end)
    return ok and live
end
local function liveActor(obj)
    return valid(obj) and not obj:IsActorBeingDestroyed()
end
local system,game,pc
local function try(fn)
    local ok,value=pcall(fn)
    if ok then return value end
end
local function currentController(c)
    if not liveActor(c) or not c:IsLocalPlayerController() then return false end
    local world=c:GetWorld()
    if not valid(world) then return false end
    local owner=try(function() return game:GetPlayerController(world,0) end)
    if valid(owner) and owner:GetAddress()~=c:GetAddress() then return false end
    local pawn=c.Pawn
    if liveActor(pawn) then
        local pawnWorld=try(function() return pawn:GetWorld() end)
        if valid(pawnWorld) and pawnWorld:GetAddress()~=world:GetAddress() then return false end
    end
    return true
end
local function controller()
    if currentController(pc) and liveActor(pc.Pawn) then return pc end
    pc=nil
    for _,c in ipairs(FindAllOf("RobberController_C") or {}) do
        if currentController(c) then
            pc=c
            if liveActor(c.Pawn) then return pc end
        end
    end
    return pc
end
-- A private Steam lobby can be a listen server even with a single player.
-- Use Unreal's local authority and live counts, never just the lobby label.
local function solo(w,c)
    if not valid(w) or not valid(c) or c:IsLocalPlayerController()~=true then
        return false,"Waiting for a local player"
    end
    local standalone=try(function() return system:IsStandalone(w) end)==true
    local mode=try(function() return game:GetGameMode(w) end)
    local server=standalone or try(function() return system:IsServer(w) end)==true
    if not server then
        -- After travel the network mode can lag. A server-only GameMode
        -- plus local authority on the controller and pawn is a second check.
        if not (liveActor(mode) and liveActor(c.Pawn) and try(function()
            return mode:HasAuthority() and c:HasAuthority() and c.Pawn:HasAuthority()
        end)==true) then return false,"Solo paused - host not confirmed" end
    end
    local state=try(function() return game:GetGameState(w) end)
    local players,spectators,count
    if valid(mode) then
        players=try(function() return mode:GetNumPlayers() end)
        spectators=try(function() return mode:GetNumSpectators() end)
    end
    if valid(state) then
        count=try(function() return state.PlayerArray:GetArrayNum() end)
        if type(count)~="number" then count=try(function() return #state.PlayerArray end) end
    end
    if (type(players)=="number" and players>1) or (type(count)=="number" and count>1)
       or (type(spectators)=="number" and spectators>0) then
        return false,"Solo paused - someone else is in the lobby"
    end
    if not standalone and (not valid(mode) or (players~=1 and count~=1) or
        (players~=nil and players~=1) or (count~=nil and count~=1)) then
        return false,"Solo paused - waiting for a one-player lobby"
    end
    return true,standalone and "offline" or "hosting alone"
end
local function same(a,b)
    return valid(a) and valid(b) and a:GetAddress()==b:GetAddress()
end
-- Each property belongs to a specific object. Never transfer a modified
-- weapon's original values to another slot, or a previous heist to a new one.
local saved,problems={},{}
local activeWorld,activePawn,activeController
local shot,protectedHP,recapture,fall,pose,scope
local resetPose,resetView
local view,previousShot,rigs,recentHealth=nil,nil,{},{}
local settle,transition=0,false
local doors,doorRefresh,doorTarget={},0,nil
local pendingDoor,phoneDelay,phoneSeen=nil,0,nil
local policeFilter,doorWatch
local traces,aimPoint,silentPoint={},nil,nil
local function clearLocal()
    doors,doorRefresh,doorTarget={},0,nil
    pendingDoor,phoneDelay,phoneSeen=nil,0,nil
    policeFilter,doorWatch=nil,nil
    traces,aimPoint,silentPoint={},nil,nil
    view,previousShot,rigs,recentHealth=nil,nil,{},{}
    shot,protectedHP,recapture,fall,pose,scope=nil,nil,nil,nil,nil,nil
end
local enemies,refresh,frame,body,positions={},0,"","",0
local function clearEnemies()
    if refresh~=0 or frame~="" or #enemies~=0 then
        enemies,refresh,frame,body,positions={},0,"","",0
        recentHealth={}
    end
end
local function release(name)
    local rec=saved[name]
    if not rec then return end
    saved[name]=nil
    if rec.last~=nil and rec.last~=rec.original and valid(rec.object) and rec.get(rec.object)==rec.last then
        rec.set(rec.object,rec.original)
        if name=="MagSize" and rec.object.BulletsLeft>rec.original then
            rec.object.BulletsLeft=rec.original
        end
    end
end
local function safe(name,fn)
    local ok=pcall(fn)
    if not ok then problems[#problems+1]=name end
end
local function discardWorld()
    -- Never call into the level being torn down, including during restore.
    saved,pc,activeController,activeWorld,activePawn={},nil,nil,nil,nil
    clearLocal()
    clearEnemies()
end
local function endFall()
    local entry=fall;fall=nil
    if entry and liveActor(entry.pawn) and entry.pawn.Health>0 then
        entry.pawn.Health=math.min(entry.hp,entry.pawn.MaxHealth)
    end
end
local function restoreAll()
    if view then safe("view",resetView) end
    if pose then safe("pose",resetPose) end
    if fall then safe("landing",endFall) end
    activeWorld,activePawn,activeController=nil,nil,nil
    clearLocal()
    clearEnemies()
    for key in pairs(saved) do safe(key,function() release(key) end) end
end
local function apply(key,obj,on,desired,get,set)
    if not on and not saved[key] then return end
    safe(key,function()
        local rec=saved[key]
        if rec and (not on or not same(rec.object,obj)) then release(key);rec=nil end
        if not on then return end
        assert(valid(obj))
        local before=get(obj)
        assert(type(before)=="number" or type(before)=="boolean")
        if not rec then
            rec={object=obj,original=before,get=get,set=set}
            saved[key]=rec
        end
        local target=desired(rec.original)
        if type(before)=="number" then
            assert(target==target and math.abs(target)<=3.40282346e38)
            if math.abs(target-before)<=math.abs(target)*0.000001 then
                rec.last=before;return
            end
        end
        if before~=target then set(obj,target) end
        rec.last=get(obj)
        if type(target)=="number" then
            assert(math.abs(rec.last-target)<=math.max(0.000001,math.abs(target)*0.000001))
        else assert(rec.last==target) end
    end)
end
local function field(obj,name,v,lo,hi,normal,relative)
    local on=v and v>=lo and v<=hi and v~=normal
    apply(name,obj,on,function(original) return relative and original*v or v end,
        function(x) return x[name] end,function(x,n) x[name]=n end)
end
local function flag(obj,name,on,wanted)
    apply(name,obj,on,function() return wanted end,
        function(x) return x[name] end,function(x,v) x[name]=v end)
end
-- Slider endpoints are a convenience. Typed values need only fit the engine field.
local function positive(v) return type(v)=="number" and v>0 and v<=3.40282346e38 end
local function multiplier(obj,name,v)
    field(obj,name,positive(v) and v or nil,0,3.40282346e38,1,true)
end
local function restoreViewport(c,focus)
    if c.bShowMouseCursor or c:IsLookInputIgnored() or c:IsMoveInputIgnored() then return end
    if try(function() return game:IsGamePaused(c:GetWorld()) end) then return end
    local ui=StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if valid(ui) then
        ui:SetInputMode_GameOnly(c)
        if focus then ui:SetFocusToGameViewport() end
    end
end
local function menuInput(c,t)
    local open=t.menuOpen==1
    -- These calls increment counters. Never push a second time while open.
    if open and saved.menuLook and saved.menuMove and saved.bShowMouseCursor and c.bShowMouseCursor then return end
    local unlock=open and ((not saved.bShowMouseCursor and not c.bShowMouseCursor) or
        (saved.bShowMouseCursor and not saved.bShowMouseCursor.original and not c.bShowMouseCursor))
    if not open and not recapture and not saved.menuLook and not saved.menuMove and not saved.bShowMouseCursor then return end
    if open then recapture=nil
    elseif saved.bShowMouseCursor and saved.bShowMouseCursor.original==false then
        recapture=os.time()
    end
    apply("menuLook",c,open,function() return true end,
        function(x) return x:IsLookInputIgnored() end,
        function(x,v) x:SetIgnoreLookInput(v) end)
    apply("menuMove",c,open,function() return true end,
        function(x) return x:IsMoveInputIgnored() end,
        function(x,v) x:SetIgnoreMoveInput(v) end)
    flag(c,"bShowMouseCursor",open,true)
    if unlock then
        -- Showing the cursor alone leaves the game in relative mouse mode.
        -- Do not reapply while typing, dragging or hovering over the overlay.
        safe("menu cursor",function()
            local ui=StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
            if valid(ui) then ui:SetInputMode_GameAndUIEx(c,nil,0,false) end
        end)
    end
    -- An alt-tab can last longer than a timer. Keep the pending handoff
    -- until the game is foreground again, unless the menu is shutting down.
    if recapture and (t.gameActive==1 or t.closing) and not open then
        recapture=nil
        safe("game viewport",function() restoreViewport(c,t.gameActive==1) end)
    end
end
local function stopRecoil(p,c,gun,on,open)
    local timeline=on and try(function() return p.AlphaRecoil end)
    local supported=on and valid(timeline)
    apply("recoilTimeline",timeline,supported,function() return 0 end,
        function(x) return x:GetPlayRate() end,function(x,v) x:SetPlayRate(v) end)
    apply("recoilTick",timeline,supported,function() return false end,
        function(x) return x:IsComponentTickEnabled() end,function(x,v) x:SetComponentTickEnabled(v) end)
    if not on then shot=nil;return end
    local playing=false
    if supported then
        safe("recoil animation",function()
            playing=timeline:IsPlaying()
            if playing then
                timeline:Stop()
                timeline:SetPlaybackPosition(0,false,false)
            end
        end)
    end
    if open then shot=nil;return end
    -- Observe the shot before a refill. Only remove a brief kick on a
    -- stationary axis. Switching slots cancels correction.
    safe("shot stabilization",function()
        local id=gun:GetAddress()
        local rot=c:GetControlRotation()
        local pitch,yaw=rot.Pitch,rot.Yaw
        local bullets=gun.BulletsLeft
        local prev=shot
        shot={id=id,pitch=pitch,yaw=yaw,bullets=bullets,remaining=0}
        if not prev or prev.id~=id then return end
        local fired=playing or bullets<prev.bullets
        if fired then
            local mgr=c.PlayerCameraManager
            if valid(mgr) then mgr:StopAllCameraShakes(true) end
        end
        local frames=fired and 3 or prev.remaining
        if frames<=0 then return end
        local dp=(pitch-prev.pitch+180)%360-180
        local dy=(yaw-prev.yaw+180)%360-180
        -- A horizontal sweep must not disable vertical kick correction.
        -- Never feed a corrected angle back into a separately moving axis.
        local fixPitch=math.abs(dp)>0.0001 and math.abs(dp)<=12
            and math.abs(p:GetInputAxisValue(FName("LookUp")))<0.0001
        local fixYaw=math.abs(dy)>0.0001 and math.abs(dy)<=6
            and math.abs(p:GetInputAxisValue(FName("LookRight")))<0.0001
        if fixPitch then rot.Pitch=prev.pitch;shot.pitch=prev.pitch end
        if fixYaw then rot.Yaw=prev.yaw;shot.yaw=prev.yaw end
        if fixPitch or fixYaw then c:SetControlRotation(rot) end
        shot.remaining=frames-1
    end)
end
local function equippedArmor(p)
    local child=p.ArmorChildActor
    if valid(child) and liveActor(child.ChildActor) then return child.ChildActor end
end
local function refillArmor(p)
    local armor=equippedArmor(p)
    if not armor or not positive(armor.ArmorMaxHealth) then return false end
    if armor.ArmorHealth<armor.ArmorMaxHealth then
        if armor.ArmorHealth<=0 then try(function() armor:HealArmor() end) end
        armor.ArmorHealth=armor.ArmorMaxHealth
    end
    return armor.ArmorHealth==armor.ArmorMaxHealth
end
local function protect(t,p,m)
    local god=t.god==1
    local on=t.protect==1 or god
    flag(p,"bCanBeDamaged",on,false)
    apply("immunity",p,on,function(v) return math.max(1,v) end,
        function(x) return x.DamageImmunity end,function(x,v) x.DamageImmunity=v end)
    if on or saved.vignette then
        local image=try(function() return p.HUDUI.ImmunityVignette end)
        apply("vignette",image,on and t.green~=1 and valid(image),function() return 0 end,
            function(x) return x:GetRenderOpacity() end,function(x,v) x:SetRenderOpacity(v) end)
    end
    if not on then
        if fall then safe("landing",endFall) end
        protectedHP=nil;return
    end
    if god then safe("armor",function() refillArmor(p) end) end
    safe("health protection",function()
        -- FallDamage is a separate character event. Keep an impact reserve
        -- during the descent without ever touching velocity or gravity.
        local falling=m.MovementMode==3 and m.Velocity.Z < -550
        if fall and not falling then endFall() end
        if not fall then
            protectedHP=god and p.MaxHealth or math.min(p.MaxHealth,math.max(protectedHP or 0,p.Health))
            if falling then fall={pawn=p,hp=protectedHP} end
        end
        if fall then
            if god or t.heal==1 then fall.hp=p.MaxHealth end
            p.Health=math.max(fall.hp,1000000)
        elseif p.Health>0 and p.Health<protectedHP then p.Health=protectedHP end
    end)
end
local function airSteer(t,c,m,w)
    if t.air~=1 or t.menuOpen==1 or t.gameActive~=1 or m.MovementMode~=3 or
       t.noclip==1 or t.flight==1 or c:IsMoveInputIgnored() then return end
    local input=m:GetLastInputVector()
    local size=math.sqrt(input.X^2+input.Y^2)
    if size<.05 then return end
    -- Steer existing horizontal momentum toward world-space movement input.
    -- Leave vertical physics and the engine's acceleration from rest alone.
    local v=m.Velocity
    local x,y=v.X,v.Y
    local speed=math.sqrt(x*x+y*y)
    if speed<1 then return end
    local u,j=input.X/size,input.Y/size
    local arc=math.acos(math.min(1,math.max(-1,(x*u+y*j)/speed)))
    local amount=math.min(arc,math.max(0,game:GetWorldDeltaSeconds(w))*24*math.min(1,size))
    if amount>=arc then v.X,v.Y=speed*u,speed*j;return end
    if x*j-y*u<0 then amount=-amount end
    local cos,sin=math.cos(amount),math.sin(amount)
    v.X,v.Y=x*cos-y*sin,x*sin+y*cos
end
local function locomotion(t,c,p,m)
    local fly=t.flight==1 or t.noclip==1
    if fly and m.MovementMode~=1 and m.MovementMode~=2 and m.MovementMode~=3 and
       not (m.MovementMode==5 and saved.flight and same(saved.flight.object,m)) then
        fly=false;problems[#problems+1]="flight mode"
    end
    if not fly or t.noclip~=1 then safe("collision",function() release("collision") end) end
    apply("flight",m,fly,function() return 5 end,
        function(x) return x.MovementMode end,
        function(x,mode) x:SetMovementMode(mode==5 and 5 or 3,0) end)
    fly=fly and saved.flight~=nil and same(saved.flight.object,m) and m.MovementMode==5
    field(m,"MaxFlySpeed",fly and positive(t.flySpeed) and t.flySpeed*100,0,3.40282346e38,0,false)
    apply("collision",p,fly and t.noclip==1,function() return false end,
        function(x) return x:GetActorEnableCollision() end,
        function(x,v) x:SetActorEnableCollision(v) end)
    apply("flightBrake",m,fly,function(v) return math.max(v,m.MaxFlySpeed*20) end,
        function(x) return x.BrakingDecelerationFlying end,function(x,v) x.BrakingDecelerationFlying=v end)
    if t.steady==1 then safe("camera shake",function()
        local manager=c.PlayerCameraManager
        if valid(manager) then manager:StopAllCameraShakes(true) end
    end) end
    if fly then
        safe("flight input",function()
            local v=m.Velocity
            local climb=(t.rise==1 and 1 or 0)-(t.descend==1 and 1 or 0)
            v.Z=t.menuOpen==1 and 0 or climb*m.MaxFlySpeed
            local dir=m:GetLastInputVector()
            if t.menuOpen==1 or (math.abs(dir.X)<0.001 and math.abs(dir.Y)<0.001) then v.X,v.Y=0,0 end
        end)
    elseif t.menuOpen~=1 and t.bhop==1 and t.rise==1 then
        safe("bhop",function() if m:IsMovingOnGround() and p:CanJump() then p:Jump() end end)
    end
end
-- Explicit one-shot requests aren't profile entries. A request can be
-- consumed once, only by the current live solo character.
local function eachActor(name,w,fn)
    local count=0
    for _,a in ipairs(FindAllOf(name) or {}) do
        if liveActor(a) and same(a:GetWorld(),w) then
            local ok,changed=pcall(fn,a)
            if not ok then problems[#problems+1]=name
            elseif changed then count=count+1 end
        end
    end
    return count
end
local function reserveAmmo(p,amount)
    local slots=p.ReserveAmmo
    local count=slots and slots:GetArrayNum() or 0
    if count<1 then return "No reserve slots equipped" end
    -- The character's setter takes zero-based game slots. UE4SS arrays
    -- use one-based indices for direct access. Verify the resulting array.
    for i=0,count-1 do try(function() p:SetReserveBulletsServer(i,amount) end) end
    local function verify()
        local current=p.ReserveAmmo
        for i=1,count do if current[i]~=amount then return false end end
        return true
    end
    if not try(verify) then
        try(function() slots:ForEach(function(_,slot) slot:set(amount) end) end)
        if not try(verify) then
            try(function() for i=1,count do slots[i]=amount end end)
        end
    end
    if try(verify) then return "Reserve set to "..amount end
    return "Reserve change not confirmed"
end
-- The frame stays fixed as the door swings. Check live state at the keypress.
local function unlock(a)
    a:UnlockDoor(true)
    if a:GetClass():GetFName():ToString()=="DoorBP_Locked_C" then
        try(function() a:DisableUnlockCollision() end)
    end
end
local function doorOpen(a)
    local state=try(function() return a["Open?"] end)
    if type(state)=="boolean" then return state end
    return try(function() return a["Open"] end)
end
local function acknowledge(id,result)
    reply="\naction="..string.format("%.0f",id).." "..result
    forceStatus=true
end
local function doorYaw(a)
    return try(function() return a.Door.RelativeRotation.Yaw end)
end
local function angleChanged(before,now)
    return before and now and math.abs((now-before+180)%360-180)>.5
end
local function doorElapsed(w)
    return game:GetWorldDeltaSeconds(w)/math.max(.001,game:GetGlobalTimeDilation(w))
end
local function doorChanged(before,after)
    return type(before)=="boolean" and type(after)=="boolean" and before~=after
end
local function checkDoor(t,w,p)
    local item=pendingDoor
    if not item then return end
    local a=item.actor
    local function finish(message)
        pendingDoor=nil
        acknowledge(item.request,message)
        print("[OARDitan] Door assist "..item.path.." - "..message.."\n")
    end
    if item.request~=lastRequest then pendingDoor=nil;return end
    if not liveActor(a) or not same(a:GetWorld(),w) then return finish("Door unavailable") end
    if t.doorAssist~=1 or t.menuOpen==1 or t.gameActive~=1 then return finish("Interaction cancelled") end
    local current,angle=doorOpen(a),doorYaw(a)
    local moved=angleChanged(item.yaw,angle)
    local changed=doorChanged(item.before,current)
    local moving=try(function() return a["Opening?"] end)==true
    item.elapsed=item.elapsed+doorElapsed(w)
    if moved or moving then item.started=true end
    if changed and (moved or (not item.yaw and not moving)) then
        return finish(current and "Door opened" or "Door closed")
    end
    if moved and not moving then return finish("Door moved") end
    if item.elapsed>2.25 then return finish("Door change unconfirmed") end
    if item.started or changed then return end
    if not doorTarget or doorTarget.id~=item.id then return finish("Door no longer selected") end
    if item.elapsed<item.next then return end
    if item.path=="input" then
        -- One key can be bound to the game and the overlay. Give the game's
        -- own interaction the first opportunity before issuing any action.
        if a["Locked?"]==true or a["PowerLocked?"]==true then
            unlock(a)
            item.path="unlock";item.next=item.elapsed+.035
            return
        end
    end
    if item.path=="input" or item.path=="unlock" then
        -- Dispatch the same two-argument event that the door's Interact
        -- component calls. The blueprint chooses the correct direction.
        local component=try(function() return a.Door end)
        if valid(component) and pcall(function()
            a:BndEvt__DoorBP_InteractComponent_K2Node_ComponentBoundEvent_0_Interact__DelegateSignature(p,component)
        end) then
            item.path="interact";item.next=item.elapsed+.25;return
        end
    end
    if item.path~="door event" then
        -- This event owns the state transition on a solo host. Never play
        -- the standalone close animation or guess OpenDoorMulti's flag.
        item.path="door event";item.next=item.elapsed+.65
        if not pcall(function() a:OpenDoorServer(p,1,false,true) end) then
            return finish("Door interaction unavailable")
        end
        return
    end
    return finish("Door did not move")
end
local function nearbyDoor(t,w,p)
    if t.doorAssist~=1 or t.gameActive~=1 or t.menuOpen==1 then
        doors,doorRefresh,doorTarget,doorWatch={},0,nil,nil
        return
    end
    if doorRefresh<=0 then
        doors={}
        eachActor("DoorBP_C",w,function(a)
            local base=try(function() return a.DoorFloor:K2_GetComponentLocation() end) or a:K2_GetActorLocation()
            doors[#doors+1]={actor=a,id=a:GetAddress(),x=base.X,y=base.Y,z=base.Z+110}
        end)
        doorRefresh=40
    end
    doorRefresh=doorRefresh-1
    local here=p:K2_GetActorLocation()
    local x,y,z=here.X,here.Y,here.Z
    local maxDistance=((positive(t.doorRange) and t.doorRange or 3)*100)^2
    local nearest,score=nil,math.huge
    local last=doorTarget and doorTarget.id
    -- Track the previously marked door across a keypress, even if a
    -- native interaction made it move before the request file arrived.
    if doorWatch then
        doorWatch.recent=math.max(0,doorWatch.recent-doorElapsed(w))
        local a=doorWatch.actor
        if not liveActor(a) or not same(a:GetWorld(),w) then doorWatch=nil
        else
            local open,angle=doorOpen(a),doorYaw(a)
            if doorChanged(doorWatch.open,open) or angleChanged(doorWatch.yaw,angle) or
               (not doorWatch.moving and a["Opening?"]==true) then doorWatch.recent=.13 end
            doorWatch.open,doorWatch.yaw,doorWatch.moving=open,angle,a["Opening?"]==true
        end
    end
    for _,item in ipairs(doors) do
        local d=(item.x-x)^2+(item.y-y)^2+(item.z-15-z)^2
        if d<=maxDistance and math.abs(item.z-15-z)<=150 then
            if item.id==last then d=d*.93 end
            local a=item.actor
            if d<score and liveActor(a) and same(a:GetWorld(),w) and try(function() return a["Opening?"] end)~=true then
                score,nearest=d,item
            end
        end
    end
    doorTarget=nearest
    if doorWatch and doorWatch.recent>0 then return end
    if not nearest then doorWatch=nil
    elseif not doorWatch or doorWatch.id~=nearest.id then
        local a=nearest.actor
        doorWatch={actor=a,id=nearest.id,open=doorOpen(a),yaw=doorYaw(a),recent=0,moving=false}
    end
end
local function runAction(action,w,p,t)
    if action==1 then
        local n=eachActor("DoorBP_C",w,function(a)
            unlock(a)
            return true
        end)
        n=n+eachActor("GarageDoor_C",w,function(a)
            if a["Open?"]~=true and a["Opening?"]~=true then a:ForceOpen();return true end
        end)
        n=n+eachActor("VaultDoor_C",w,function(a)
            if a["Open?"]~=true then a:OpenVault();return true end
        end)
        return n.." doors processed"
    elseif action==3 then
        return refillArmor(p) and "Armor refilled" or "No armor equipped"
    elseif action==4 then
        return reserveAmmo(p,math.floor(math.min(2147483647,math.max(1,t.reserveAmount or 300))))
    elseif action==5 then
        local gun=p.HoldingGun
        if not liveActor(gun) then return "Equip a firearm first" end
        gun.BulletsLeft=gun.MagSize
        return "Magazine refilled"
    elseif action==6 then
        if t.doorAssist~=1 or t.gameActive~=1 or t.menuOpen==1 then return "Door assist inactive" end
        if doorWatch and doorWatch.recent>0 then return "Door already moving" end
        if not doorTarget then return "No nearby door" end
        local a=doorTarget.actor
        if not liveActor(a) or not same(a:GetWorld(),w) or a["Opening?"]==true then return "Door unavailable" end
        pendingDoor={actor=a,id=doorTarget.id,request=lastRequest,before=doorOpen(a),yaw=doorYaw(a),
            path="input",elapsed=0,next=.05}
        return nil
    end
    return "Unknown action"
end
local function actions(t,w,p)
    if not t.request or t.request<=lastRequest then return end
    lastRequest=t.request
    if not t.issued or math.abs(os.time()-t.issued)>3 then return end
    local ok,result=pcall(runAction,t.action,w,p,t)
    if ok and pendingDoor and pendingDoor.request==lastRequest then return end
    acknowledge(lastRequest,ok and result or "Action unavailable")
    if not ok then print("[OARDitan] action "..tostring(result).."\n") end
end
-- Keys include the actor instance so different objects keep their own
-- restore values. No edits to inventory services, accounts or save files.
local function silencePhones(w)
    phoneDelay=phoneDelay-game:GetWorldDeltaSeconds(w)
    if phoneDelay>0 then return end
    phoneDelay=.12
    local current={}
    eachActor("GuardPhone_C",w,function(a)
        local id=a:GetAddress()
        local enabled=try(function() return a["Active?"] end)
        if type(enabled)~="boolean" then enabled=try(function() return a.Active end) end
        if enabled==true or (enabled~=false and not (phoneSeen and phoneSeen[id])) then
            a:StopPhoneAlert()
        end
        current[id]=true
    end)
    phoneSeen=current
end
-- Timers are serviced independently of an actor's ReceiveTick. Only
-- resume timers that this toggle actually paused, and only if still present.
local waveEvents={"SpawnPoliceInWave","SpawnSpecialPolice","SpecialsWave","NewWave",
    "ForceNewWave","ForceSpawnPolice","PowerboxRush"}
local function pauseWaveEvent(a,name,effect)
    if not try(function() return system:K2_TimerExists(a,name) end) then return end
    effect("timer."..name,a,a,function() return true end,
        function(x) return system:K2_IsTimerPaused(x,name) end,
        function(x,v)
            if not liveActor(x) or not system:K2_TimerExists(x,name) then return end
            if v then system:K2_PauseTimer(x,name) else system:K2_UnPauseTimer(x,name) end
        end)
end
local function worldEdits(t,w,p)
    local stealth=t.invisible==1
    local bounds=t.bounds==1
    local loot=positive(t.loot) and t.loot or 1
    local blockWaves=t.noPolice==1
    if not scope and not stealth and not bounds and not blockWaves and loot==1 then return end
    local settings=tostring(stealth).."/"..tostring(bounds).."/"..tostring(loot).."/"..tostring(blockWaves)
    if scope and scope.settings==settings and scope.next>0 then
        scope.next=scope.next-1
        return
    end
    local current,watchers={},{}
    local function effect(group,a,target,value,getter,setter)
        if not valid(target) then return end
        local key="level."..group.."."..a:GetAddress()
        current[key]=true
        apply(key,target,true,value,getter,setter)
    end
    local function collision(a)
        effect("volume",a,a,function() return false end,
            function(x) return x:GetActorEnableCollision() end,function(x,v) x:SetActorEnableCollision(v) end)
    end
    local function overlap(group,a,component)
        if valid(component) then
            effect(group,a,component,function() return false end,
                function(x) return x:GetGenerateOverlapEvents() end,function(x,v) x:SetGenerateOverlapEvents(v) end)
        end
    end
    local function observe(a,kind)
        local id=a:GetAddress()
        local spot=try(function() return a.SpotPlayerComponent end)
        watchers[id]={actor=a,spot=spot,kind=kind}
    end
    local function quiet(group,a,s,name,wanted)
        if try(function() return s[name] end)~=nil then
            effect(group,a,s,function() return wanted end,function(x) return x[name] end,function(x,v) x[name]=v end)
        end
    end
    local function stopSense(a)
        local s=try(function() return a.PawnSensing end)
        if valid(s) then
            -- PawnSensing uses its own timer, independent of actor ticking.
            effect("sense",a,s,function() return false end,function(x) return x.bEnableSensingUpdates end,
                function(x,v) x:SetSensingUpdatesEnabled(v) end)
            quiet("vision",a,s,"bSeePawns",false)
            quiet("noise",a,s,"bHearNoises",false)
            quiet("visionRadius",a,s,"SightRadius",0)
            quiet("hearing",a,s,"HearingThreshold",0)
            quiet("hearingLOS",a,s,"LOSHearingThreshold",0)
        end
    end
    local function sensor(a)
        local kind=a:GetClass():GetFName():ToString()
        observe(a,kind)
        stopSense(a)
        quiet("sensing",a,a,"Sensing?",false)
        if kind=="NPC_Guard_C" then
            local child=try(function() return a.SenseActor.ChildActor end)
            if liveActor(child) and same(child:GetWorld(),w) then stopSense(child) end
            overlap("proximity",a,a.Sphere)
            overlap("escort",a,a.EscortSphere)
        elseif kind~="Civilian_NPC_C" then
            overlap("policeProximity",a,a.Sphere)
        end
    end
    if stealth then
        eachActor("NPC_Guard_C",w,sensor)
        eachActor("SensingActor_C",w,stopSense)
        eachActor("NPC_Police_base_C",w,sensor)
        eachActor("Civilian_NPC_C",w,sensor)
        eachActor("RestrictedAreaVolume_C",w,collision)
        eachActor("CameraBP_C",w,function(a)
            observe(a,"CameraBP_C")
            quiet("ignore",a,a,"Ignored?",true)
            effect("camera",a,a,function() return false end,
                function(x) return x:IsActorTickEnabled() end,function(x,v) x:SetActorTickEnabled(v) end)
            overlap("view",a,a.CameraViewCollision)
        end)
    end
    if blockWaves then
        eachActor("PoliceWaveSpawner_C",w,function(a)
            for _,name in ipairs(waveEvents) do pauseWaveEvent(a,name,effect) end
            quiet("wavePause",a,a,"WavePause?",true)
            quiet("waveCap",a,a,"MaxPoliceAmount",0)
            quiet("waveScale",a,a,"WaveMultiplier",0)
            quiet("spawnScale",a,a,"MaxSpawnMultiplier",0)
            effect("waveTick",a,a,function() return false end,
                function(x) return x:IsActorTickEnabled() end,function(x,v) x:SetActorTickEnabled(v) end)
        end)
    end
    if bounds then eachActor("BP_AreaBoundsBlockingVolume_C",w,collision) end
    if loot~=1 then
        eachActor("Money_base_C",w,function(a)
            effect("cash",a,a,function(v) return math.floor(math.min(2147483647,v*loot)+.5) end,
                function(x) return x.Value end,function(x,v) x.Value=v end)
        end)
    end
    if scope then
        for key in pairs(scope.keys) do
            if not current[key] then safe(key,function() release(key) end) end
        end
    end
    scope=(stealth or bounds or loot~=1 or blockWaves) and {settings=settings,keys=current,watchers=watchers,next=(stealth or blockWaves) and 12 or 45} or nil
end
-- Follow active spotting components between actor refreshes. A new detection
-- is cancelled while the warning is still building, before a full alarm.
local function conceal(t,p)
    if t.invisible~=1 or not scope then return end
    for _,entry in pairs(scope.watchers) do
        local a,spot=entry.actor,entry.spot
        if liveActor(a) then
            if valid(spot) and same(spot.SpottedPlayer,p) then try(function() spot:UnspotPlayer() end) end
            if entry.kind~="CameraBP_C" and entry.kind~="Civilian_NPC_C" then
                -- Release the current robber only. Never restore an obsolete
                -- target after a restart or undo an already triggered alarm.
                if same(try(function() return a.TargetPlayer end),p) then
                    try(function() a.TargetPlayer=nil end)
                end
                if entry.kind~="NPC_Guard_C" and same(try(function() return a.OverlappedPlayer end),p) then
                    try(function() a.OverlappedPlayer=nil end)
                end
            end
        end
    end
end
local function weapons(t,gun,held)
    local function integer(name,scale)
        apply(name,gun,held and positive(scale) and scale~=1,
            function(v) return math.max(1,math.min(2147483647,math.floor(v*scale+.5))) end,
            function(x) return x[name] end,function(x,v) x[name]=v end)
    end
    integer("Damage",t.damage)
    integer("MagSize",t.magSize)
    multiplier(gun,"Range",held and t.range)
    flag(gun,"Auto?",held and t.automatic==1,true)
    if held and (t.magSize or 1)~=1 and saved.MagSize then
        if gun.BulletsLeft>gun.MagSize then gun.BulletsLeft=gun.MagSize end
    end
end
-- Pose changes belong to the local mesh only. Never rotate the capsule,
-- controller, camera or movement vector for a model pose.
local function wrap(n) return (n+180)%360-180 end
resetView=function()
    local prev=view;view=nil
    if prev and valid(prev.cam) then prev.cam:K2_SetRelativeLocation(prev.base,false,{},true) end
end
local function thirdPerson(t,p,c)
    local enabled=t.third==1
    local mesh=p.Mesh
    -- Only suppress rendering for the owning view. Keep the pose, animation,
    -- interactions, collision, held item and camera independent of visibility.
    local hide=not enabled and (t.spin==1 or t.backwards==1)
    local function ownerVisibility(key,part,on,hidden)
        apply(key,part,on and valid(part),function() return hidden end,
            function(x) return x.bOwnerNoSee end,function(x,v) x:SetOwnerNoSee(v) end)
    end
    ownerVisibility("viewBody",mesh,enabled or hide,hide)
    -- Offscreen animation must still refresh sockets used by the hand.
    local tick=hide and valid(mesh) and try(function() return mesh.VisibilityBasedAnimTickOption end)
    apply("poseTick",mesh,type(tick)=="number",function() return 0 end,
        function(x) return x.VisibilityBasedAnimTickOption end,function(x,v) x.VisibilityBasedAnimTickOption=v end)
    local armor=hide and try(function() return equippedArmor(p).ArmorMesh end)
    local mask=hide and try(function() return p.MaskBP.ChildActor.MaskMesh end)
    ownerVisibility("viewArmor",armor,hide,true)
    ownerVisibility("viewMask",mask,hide,true)
    local cam=p.Camera
    if view and (not enabled or not same(cam,view.cam)) then resetView() end
    if not enabled or not valid(cam) then return end
    if not view then
        local rel=cam.RelativeLocation
        view={cam=cam,base={X=rel.X,Y=rel.Y,Z=rel.Z}}
    end
    local origin=p:K2_GetActorLocation()
    local x,y,z=origin.X,origin.Y,origin.Z+(p.BaseEyeHeight or 64)
    local rot=c:GetControlRotation()
    local yaw,pitch=math.rad(rot.Yaw),math.rad(rot.Pitch)
    local back,side=t.camDist or 240,t.shoulder or 45
    local along=back*math.cos(pitch)
    cam:K2_SetWorldLocation({X=x-math.cos(yaw)*along-math.sin(yaw)*side,
        Y=y-math.sin(yaw)*along+math.cos(yaw)*side,Z=z+(t.camLift or 16)-back*math.sin(pitch)},false,{},true)
end
local function setPose(mesh,pitch,yaw,roll)
    local desired={Pitch=pitch,Yaw=yaw,Roll=roll}
    mesh:K2_SetRelativeRotation(desired,false,{},true)
end
resetPose=function()
    local entry=pose;pose=nil
    if entry and valid(entry.mesh) then
        setPose(entry.mesh,entry.pitch,entry.yaw,entry.roll)
    end
end
local function updatePose(t,p,w)
    if t.spin~=1 and t.backwards~=1 then
        if pose then resetPose() end
        return
    end
    local mesh=p.Mesh
    if pose and not same(pose.mesh,mesh) then resetPose() end
    if not valid(mesh) then return end
    if not pose then
        local rot=mesh.RelativeRotation
        pose={mesh=mesh,pitch=rot.Pitch,yaw=rot.Yaw,roll=rot.Roll,angle=0}
    end
    local off=180
    if t.spin==1 then
        local dt=game:GetWorldDeltaSeconds(w)/math.max(.001,game:GetGlobalTimeDilation(w))
        pose.angle=wrap(pose.angle+(t.spinRate or 180)*math.min(.1,dt))
        off=pose.angle
    end
    if math.abs(wrap(mesh.RelativeRotation.Yaw-pose.yaw-off))>.01 then
        setPose(mesh,pose.pitch,wrap(pose.yaw+off),pose.roll)
    end
end

-- Only known hostile NPC types belonging to the active solo world.
local kinds={
    NPC_Guard_C=1,NPC_Police_base_C=2,NPC_Police_regular_C=2,
    NPC_Police_Swat_C=2,NPC_Police_Helmet_C=2,NPC_Police_Juggernaut_C=2,
    NPC_Police_BlindingShield_C=2,NPC_Police_Shield_C=2,
    NPC_Interceptor_C=2,NPC_PowerboxDefuser_C=2
}
-- A level script or an already scheduled event can still add officers.
-- Remember the exact roster on activation. Never remove guards, civilians,
-- existing officers, pickups, or actors from another world.
local function filterPolice(t,w)
    if t.noPolice~=1 then policeFilter=nil;return end
    local first=policeFilter==nil
    local state=policeFilter or {existing={},wait=0,removed=0,start=try(function() return game:GetTimeSeconds(w) end)}
    local dt=game:GetWorldDeltaSeconds(w)
    state.wait=state.wait-math.max(dt,dt/math.max(.001,game:GetGlobalTimeDilation(w)))
    if state.wait>0 then return end
    state.wait=.065
    local now=try(function() return game:GetTimeSeconds(w) end)
    local removed={}
    local function visit(a)
        if not liveActor(a) or not same(a:GetWorld(),w) then return end
        local name=a:GetClass():GetFName():ToString()
        if kinds[name]~=2 then return end
        local id=a:GetAddress()
        local identity=try(function() return a:GetFullName() end) or name
        if first then state.existing[id]=identity;return end
        if state.existing[id]==identity or a.Health<=0 or a["Dead?"]==true then return end
        local age=try(function() return a:GetGameTimeSinceCreation() end)
        if now and state.start and age and age>now-state.start+.02 then
            state.existing[id]=identity;return
        end
        -- The actor is a new police arrival. Despawn without combat, loot
        -- or a kill credit. Do not retain the actor wrapper after this call.
        a:K2_DestroyActor()
        removed[id]=true
        state.removed=state.removed+1
    end
    local before=state.removed
    local list=FindAllOf("NPCBase_C") or {}
    local failed=false
    for _,a in ipairs(list) do
        if not pcall(visit,a) then failed=true end
    end
    if failed then problems[#problems+1]="police scan" end
    if first and failed then return end
    policeFilter=state
    if state.removed~=before then
        for i=#enemies,1,-1 do
            local id=enemies[i].id
            if removed[id] then table.remove(enemies,i);recentHealth[id]=nil end
        end
        body="";positions=0
        if before==0 then print("[OARDitan] No police spawning intercepted a new arrival\n") end
    end
end
local function findEnemies(world)
    local last={}
    for _,row in ipairs(enemies) do last[row.id]=row.maximum end
    enemies={}
    local function add(a)
        if not liveActor(a) or not same(a:GetWorld(),world) then return end
        local class=a:GetClass()
        local kind=kinds[class:GetFName():ToString()]
        if kind and a.Health>0 then
            local id=a:GetAddress()
            local height=88
            local capsule=a.CapsuleComponent
            if valid(capsule) then height=capsule:GetScaledCapsuleHalfHeight() end
            local maxHP=last[id] or try(function() return class:GetCDO().Health end)
            if type(maxHP)~="number" or maxHP<=0 then maxHP=100 end
            enemies[#enemies+1]={actor=a,kind=kind,id=id,height=height,maximum=math.max(a.Health,maxHP)}
        end
    end
    for _,a in ipairs(FindAllOf("NPCBase_C") or {}) do pcall(add,a) end
    refresh=40;positions=0
end
-- Standard UE, Mixamo and bip rig aliases. Store names, not references to
-- temporary engine return values. The overlay skips missing limbs.
local aliases={
    {"head"},{"neck01","neck"},{"spine03","spine2","chest","spine02","spine1"},
    {"pelvis","hips","hip","spine"},
    {"upperarml","leftarm","lupperarm"},{"lowerarml","leftforearm","lforearm"},{"handl","lefthand","lhand"},
    {"upperarmr","rightarm","rupperarm"},{"lowerarmr","rightforearm","rforearm"},{"handr","righthand","rhand"},
    {"thighl","leftupleg","lthigh"},{"calfl","leftleg","lcalf"},{"footl","leftfoot","lfoot"},
    {"thighr","rightupleg","rthigh"},{"calfr","rightleg","rcalf"},{"footr","rightfoot","rfoot"}
}
local function getRig(mesh)
    local asset=mesh.SkeletalMesh
    local id=valid(asset) and asset:GetAddress() or mesh:GetAddress()
    if rigs[id] then return rigs[id] end
    local names,rig={},{}
    for i=0,math.min(mesh:GetNumBones(),250)-1 do
        local name=mesh:GetBoneName(i):ToString()
        names[name:lower():gsub("[^a-z0-9]",""):gsub("^mixamorig",""):gsub("^bip0*1","")]=name
    end
    for i,list in ipairs(aliases) do
        for _,name in ipairs(list) do
            if names[name] then rig[i]=FName(names[name]);break end
        end
    end
    rigs[id]=rig
    return rig
end
local function joint(mesh,rig,i)
    if not rig[i] then return end
    local pos=mesh:GetSocketLocation(rig[i])
    return pos.X,pos.Y,pos.Z
end
local function boneFrame(a,x,y,z)
    local mesh=a.Mesh
    if not valid(mesh) then return "" end
    local rig=getRig(mesh)
    local offsets,mask={},0
    for i=1,16 do
        local px,py,pz=joint(mesh,rig,i)
        if px and math.abs(px-x)<250 and math.abs(py-y)<250 and math.abs(pz-z)<250 then
            offsets[i]=string.format(" %.1f %.1f %.1f",px-x,py-y,pz-z)
            mask=mask+2^(i-1)
        else offsets[i]=" 0 0 0" end
    end
    if mask==0 then return "" end
    return " "..string.format("%d",mask)..table.concat(offsets)
end
local atan2=math.atan2 or function(y,x) return math.atan(y,x) end
-- One choice supplies the actual aim point and its on-screen tracer.
-- The angle test uses the same camera that produces the overlay.
local function selectNPC(t,c,p,chest,fov,through,gun)
    local cam=c.PlayerCameraManager
    if not valid(cam) then return end
    local pos=cam:GetCameraLocation()
    local x,y,z=pos.X,pos.Y,pos.Z
    local r=cam:GetCameraRotation()
    local pitch,yaw=math.rad(r.Pitch),math.rad(r.Yaw)
    local forward=math.cos(pitch)
    local fx,fy,fz=forward*math.cos(yaw),forward*math.sin(yaw),math.sin(pitch)
    local threshold=math.cos(math.rad(math.min(180,math.max(0,fov))*.5))
    local wallRange=through and t.wallbang==1 and (positive(gun.Range) and gun.Range or 20000)
    local origin=try(function() return p:K2_GetActorLocation() end)
    local ox,oy,oz=x,y,z
    if origin then ox,oy,oz=origin.X,origin.Y,origin.Z end
    local best
    local function consider(item)
        local a=item.actor
        if not liveActor(a) or not same(a:GetWorld(),activeWorld) or a.Health<=0 or
           try(function() return a["Dead?"] end)==true or try(function() return a["TiedUp?"] end)==true then return end
        local center=a:K2_GetActorLocation()
        local ax,ay,az=center.X,center.Y,center.Z
        if (ax-x)*fx+(ay-y)*fy+(az-z)*fz < -item.height then return end
        local px,py,pz
        local mesh=a.Mesh
        if valid(mesh) then
            local rig=getRig(mesh)
            px,py,pz=joint(mesh,rig,chest and 3 or 1)
            if not px and not chest then
                px,py,pz=joint(mesh,rig,2)
                if px then pz=pz+12 end
            end
        end
        -- Discard stale sockets on ragdolls or during a mesh change.
        if not px or (px-ax)^2+(py-ay)^2+(pz-az)^2>180^2 then
            local h=try(function() return a.CapsuleComponent:GetScaledCapsuleHalfHeight() end) or item.height
            px,py,pz=ax,ay,az+h*(chest and .28 or .74)
        end
        local dx,dy,dz=px-x,py-y,pz-z
        local distance=math.sqrt(dx*dx+dy*dy+dz*dz)
        if distance<10 then return end
        local dot=(dx*fx+dy*fy+dz*fz)/distance
        if dot<threshold then return end
        local score=-dot
        if t.priority==1 then score=(px-ox)^2+(py-oy)^2+(pz-oz)^2
        elseif t.priority==2 then score=a.Health end
        if best and (score>best.score or (score==best.score and dot<=best.dot)) then return end
        if not (wallRange and distance<=wallRange) and not c:LineOfSightTo(a,pos,false) then return end
        -- In third person the camera orbits the player's eye. Solve the
        -- offset from that pivot so aiming does not chase the last camera.
        local horizontal=math.sqrt(dx*dx+dy*dy)
        local turn=atan2(dy,dx)
        if t.third==1 and origin then
            local u,v,side=px-ox,py-oy,t.shoulder or 45
            local range=math.sqrt(u*u+v*v)
            if range<=math.abs(side)+1 then return end
            horizontal=math.sqrt(range*range-side*side)
            turn=atan2(v,u)-math.asin(side/range)
            dz=pz-oz-(p.BaseEyeHeight or 64)-(t.camLift or 16)
        end
        best={actor=a,x=px,y=py,z=pz,score=score,dot=dot,pitch=math.deg(atan2(dz,horizontal)),yaw=math.deg(turn)}
    end
    for _,item in ipairs(enemies) do pcall(consider,item) end
    return best
end
-- A ShootHit may be empty or still refer to an earlier location. Only
-- accept an endpoint near this shot's forward direction, within gun range.
local function shotPath(c,p,gun)
    local cam=c.PlayerCameraManager
    if not valid(cam) then return end
    local pos=cam:GetCameraLocation()
    local x,y,z=pos.X,pos.Y,pos.Z
    local rot=cam:GetCameraRotation()
    local pitch,yaw=math.rad(rot.Pitch),math.rad(rot.Yaw)
    local h=math.cos(pitch)
    local fx,fy,fz=h*math.cos(yaw),h*math.sin(yaw),math.sin(pitch)
    local distance=positive(gun.Range) and gun.Range or 20000
    local b={x=x,y=y,z=z,dx=fx,dy=fy,dz=fz,limit=distance}
    local hit=try(function() return p.ShootHit end)
    local function use(v)
        if not v then return false end
        local u,j,k=v.X,v.Y,v.Z
        if u==0 and j==0 and k==0 then return false end
        local a,d,e=u-x,j-y,k-z
        local depth=a*fx+d*fy+e*fz
        if depth<4 or depth>distance+500 then return false end
        local side2=a*a+d*d+e*e-depth*depth
        if side2>(16+depth*.12)^2 then return false end
        b.u,b.v,b.w=u,j,k
        return true
    end
    if hit then
        local start=try(function() return hit.TraceStart end)
        local near=not start or (start.X-x)^2+(start.Y-y)^2+(start.Z-z)^2<=650^2
        if near then
            if try(function() return hit.bBlockingHit and use(hit.ImpactPoint) end) then
                b.blocked=true
                b.hit=try(function() return hit.Actor:Get() end)
            else try(function() use(hit.TraceEnd) end) end
        end
    end
    if not b.u then b.u,b.v,b.w=x+fx*distance,y+fy*distance,z+fz*distance end
    return b
end
local function newTrace(t,gun,b)
    local start=try(function() return gun.Muzzle:K2_GetComponentLocation() end)
    local x,y,z=b.x,b.y,b.z
    local usable=false
    if start and (start.X~=0 or start.Y~=0 or start.Z~=0) then
        local a,d,e=start.X-x,start.Y-y,start.Z-z
        local depth=a*b.dx+d*b.dy+e*b.dz
        local dist2=a*a+d*d+e*e
        usable=depth>2 and dist2<=650^2 and dist2-depth*depth>(depth*.008)^2
    end
    if usable then
        x,y,z=start.X,start.Y,start.Z
    else
        -- A missing, behind-camera or on-axis muzzle would project to a point.
        local down=math.abs(b.dz)>.995 and 0 or 6
        x,y,z=x+25*b.dx+(6-down),y+25*b.dy,z+25*b.dz-down
    end
    traces[#traces+1]={x=x,y=y,z=z,u=b.u,v=b.v,w=b.w,time=t.traceLife or .45}
    if #traces>32 then table.remove(traces,1) end
end
local function ageTraces(t,w)
    if t.tracers~=1 then traces={};return end
    local dilation=math.max(.001,game:GetGlobalTimeDilation(w))
    local elapsed=math.max(.001,math.min(.25,game:GetWorldDeltaSeconds(w)/dilation))
    for i=#traces,1,-1 do
        traces[i].time=traces[i].time-elapsed
        if traces[i].time<=0 then table.remove(traces,i) end
    end
end
-- Extend a straight shot to the first hostile capsule it actually crosses.
-- No target cone, cursor rotation, environment changes or extra damage for
-- registered hits. This runs only inside the one-player authority check.
local function wallTarget(c,b)
    local best,first=nil,b.limit
    local function consider(item)
        local a=item.actor
        if not liveActor(a) or not same(a:GetWorld(),activeWorld) or a.Health<=0 or
           a["Dead?"]==true or a["TiedUp?"]==true then return end
        local loc=a:K2_GetActorLocation()
        local x,y,z=loc.X-b.x,loc.Y-b.y,loc.Z-b.z
        local radius=try(function() return a.CapsuleComponent:GetScaledCapsuleRadius() end) or 32
        local half=math.max(0,item.height-radius)
        local ahead=x*b.dx+y*b.dy+z*b.dz
        if ahead<=0 or ahead>first+item.height then return end
        local norm=b.dx*b.dx+b.dy*b.dy
        local t=math.huge
        if norm>1e-8 then
            local dot=x*b.dx+y*b.dy
            local disc=dot*dot-norm*(x*x+y*y-radius*radius)
            if disc>=0 then
                local side=(dot-math.sqrt(disc))/norm
                if math.abs(side*b.dz-z)<=half then t=side end
            end
        end
        for _,endZ in ipairs({z+half,z-half}) do
            local dot=x*b.dx+y*b.dy+endZ*b.dz
            local disc=dot*dot-(x*x+y*y+endZ*endZ-radius*radius)
            if disc>=0 then t=math.min(t,dot-math.sqrt(disc)) end
        end
        if t<=0 or t>=first then return end
        first=t
        best={actor=a,x=b.x+t*b.dx,y=b.y+t*b.dy,z=b.z+t*b.dz}
    end
    for _,item in ipairs(enemies) do pcall(consider,item) end
    if not best then return end
    local depth=(b.u-b.x)*b.dx+(b.v-b.y)*b.dy+(b.w-b.z)*b.dz
    if b.blocked and depth+2<first then return best end
    if not c:LineOfSightTo(best.actor,c.PlayerCameraManager:GetCameraLocation(),false) then return best end
end
local function aimControls(t,c,p,w,gun,held)
    if not held or t.menuOpen==1 or t.gameActive~=1 or c.bShowMouseCursor or c:IsLookInputIgnored()
        or (t.aim~=1 and t.silent~=1 and t.tracers~=1 and t.wallbang~=1) then
        previousShot=nil;return
    end
    local bullets=gun.BulletsLeft
    local key=gun:GetAddress()
    local fired=previousShot and previousShot.id==key and bullets<previousShot.count
    previousShot={id=key,count=(t.refill==1 and gun.MagSize or bullets)}
    local ray=fired and (t.wallbang==1 or t.tracers==1) and try(function() return shotPath(c,p,gun) end)
    if t.silent==1 and (fired or t.targetLine==1) then
        silentPoint=selectNPC(t,c,p,t.silentChest==1,t.silentFov or 25,t.wallSilent==1,gun)
    end
    if t.aim==1 and (t.holdAim~=1 or t.aimDown==1) then
        local target=selectNPC(t,c,p,t.chest==1,t.aimFov or 45,t.wallAim==1,gun)
        aimPoint=target
        if target then
            local rot=c:GetControlRotation()
            local smooth=t.smooth or 0
            local fraction=smooth<=0 and 1 or 1-math.exp(-game:GetWorldDeltaSeconds(w)*1000/smooth)
            rot.Pitch=rot.Pitch+wrap(target.pitch-rot.Pitch)*fraction
            rot.Yaw=rot.Yaw+wrap(target.yaw-rot.Yaw)*fraction
            c:SetControlRotation(rot)
            if shot then shot.pitch,shot.yaw=rot.Pitch,rot.Yaw end
        end
    end
    if fired and (t.silent==1 or t.wallbang==1) then
        local registered=false
        for _,item in ipairs(enemies) do
            if recentHealth[item.id] and liveActor(item.actor) and item.actor.Health<recentHealth[item.id] then
                registered=true;break
            end
        end
        local hit=ray and ray.hit or try(function() return p.ShootHit.Actor:Get() end)
        if valid(hit) then
            local name=hit:GetClass():GetFName():ToString()
            if kinds[name] or name=="Civilian_NPC_C" or name=="PlayerCharacter_C" then registered=true end
        end
        if not registered then
            -- Explicit silent targeting uses the configured priority. Without
            -- that opt-in, keep the original straight-through shot behavior.
            local chosen=t.wallbang==1 and t.wallSilent==1 and silentPoint
            local behind=not chosen and t.wallbang==1 and ray and wallTarget(c,ray)
            local target=chosen or behind or silentPoint
            if target and target.actor.Health==recentHealth[target.actor:GetAddress()] then
                target.actor:TakeDamage(math.max(1,gun.Damage),p)
                if ray and (behind or chosen) then ray.u,ray.v,ray.w=target.x,target.y,target.z end
            end
        end
    end
    if fired and ray and t.tracers==1 then safe("bullet trace",function() newTrace(t,gun,ray) end) end
    if t.silent==1 or t.wallbang==1 then
        for _,item in ipairs(enemies) do
            if liveActor(item.actor) then recentHealth[item.id]=item.actor.Health end
        end
    end
end

local function sample(t,c,w)
    local cam=c.PlayerCameraManager
    if not valid(cam) or #enemies==0 then return "" end
    local loc=cam:GetCameraLocation()
    local x,y,z=loc.X,loc.Y,loc.Z
    local rot=cam:GetCameraRotation()
    local pitch,yaw,roll=rot.Pitch,rot.Yaw,rot.Roll
    local fov=cam:GetFOVAngle()
    if fov<=0 or fov>=180 then return "" end
    -- Reproject the latest camera on each frame. Reuse the NPC positions
    -- for one intervening frame, especially during fast turns.
    if positions>0 and body~="" then
        positions=positions-1
        return string.format("%.2f %.2f %.2f %.3f %.3f %.3f %.3f",x,y,z,pitch,yaw,roll,fov)..body
    end
    positions=1;body=""
    local maxD=((t.espRange or 100)*100)^2
    local cp,sp,cy,sy=math.cos(math.rad(pitch)),math.sin(math.rad(pitch)),math.cos(math.rad(yaw)),math.sin(math.rad(yaw))
    local tangent=math.tan(math.rad(fov)*.5)
    local rows={}
    local function add(item)
        if (item.kind==1 and t.guards~=1) or (item.kind==2 and t.police~=1) then return end
        local a=item.actor
        if not liveActor(a) or not same(a:GetWorld(),w) or a.Health<=0 then return end
        if try(function() return a["Dead?"] end)==true or try(function() return a["TiedUp?"] end)==true then return end
        local pos=a:K2_GetActorLocation()
        local dx,dy,dz=pos.X-x,pos.Y-y,pos.Z-z
        local d=dx*dx+dy*dy+dz*dz
        if d>maxD then return end
        -- Skip socket reads for off-screen actors. Keep a margin for movement.
        local front=cp*(cy*dx+sy*dy)+sp*dz
        if front<1 or math.abs(cy*dy-sy*dx)>front*tangent*1.3+item.height then return end
        item.maximum=math.max(item.maximum,a.Health)
        rows[#rows+1]={d=d,actor=a,x=x+dx,y=y+dy,z=z+dz,line=string.format("%.2f %.2f %.2f %.1f %d %d %d",
            x+dx,y+dy,z+dz,item.height,a.Health,item.kind,item.maximum)}
    end
    local failed=false
    for _,item in ipairs(enemies) do
        if not pcall(add,item) then failed=true end
    end
    if failed and #rows==0 then problems[#problems+1]="NPC location" end
    if #rows==0 then return "" end
    table.sort(rows,function(a,b) return a.d<b.d end)
    local out={}
    for i=1,math.min(#rows,64) do
        local row=rows[i]
        local bones=""
        if (t.skeleton==1 or t.chams==1) and i<=32 then
            bones=try(function() return boneFrame(row.actor,row.x,row.y,row.z) end) or ""
        end
        out[#out+1]=row.line..bones
    end
    body="\n"..table.concat(out,"\n")
    return string.format("%.2f %.2f %.2f %.3f %.3f %.3f %.3f",x,y,z,pitch,yaw,roll,fov)..body
end
-- Optional tagged world-space rows share the ESP camera snapshot.
-- A camera-only frame is valid, including when there is no target.
local function sceneFrame(t,c,w,overlay)
    local scene=overlay and sample(t,c,w) or ""
    local rings=(t.aim==1 and t.aimRing==1) or (t.silent==1 and t.silentRing==1)
    if not rings and not doorTarget and #traces==0 and not (t.targetLine==1 and (aimPoint or silentPoint)) then return scene end
    if scene=="" then
        local cam=c.PlayerCameraManager
        if not valid(cam) then return "" end
        local pos=cam:GetCameraLocation()
        local x,y,z=pos.X,pos.Y,pos.Z
        local rot=cam:GetCameraRotation()
        scene=string.format("%.2f %.2f %.2f %.3f %.3f %.3f %.3f",x,y,z,rot.Pitch,rot.Yaw,rot.Roll,cam:GetFOVAngle())
    end
    local function point(tag,pt)
        if pt then scene=scene..string.format("\n%s %.2f %.2f %.2f",tag,pt.x,pt.y,pt.z) end
    end
    if t.targetLine==1 then point("A",aimPoint);point("S",silentPoint) end
    point("D",doorTarget)
    for _,b in ipairs(traces) do
        scene=scene..string.format("\nB %.2f %.2f %.2f %.2f %.2f %.2f %.2f",b.x,b.y,b.z,b.u,b.v,b.w,b.time)
    end
    return scene
end
local function updateHeist(t,w,p)
    if t.doorAssist==1 or doorTarget or #doors>0 then
        safe("nearby door",function() nearbyDoor(t,w,p) end)
    end
    actions(t,w,p)
    if pendingDoor then safe("door state",function() checkDoor(t,w,p) end) end
    if t.phones==1 then safe("phones",function() silencePhones(w) end) else phoneDelay,phoneSeen=0,nil end
    if t.noPolice==1 or policeFilter then safe("police",function() filterPolice(t,w) end) end
    safe("heist",function() worldEdits(t,w,p) end)
    safe("concealment",function() conceal(t,p) end)
end
local function update(t,measure)
    problems={}
    if not t or t.enabled~=1 or t.protocol~=9 or math.abs(os.time()-t.timestamp)>5 then
        if activeController and liveActor(activeController) then
            menuInput(activeController,{gameActive=t and t.gameActive,closing=true})
        end
        restoreAll();pc=nil;return "Menu closed"
    end
    if not valid(system) then system=StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end
    if not valid(game) then game=StaticFindObject("/Script/Engine.Default__GameplayStatics") end
    if not valid(system) or not valid(game) then restoreAll();return "Waiting for Unreal" end
    local c=controller()
    if not valid(c) then discardWorld();return "Waiting for a solo heist" end
    local w=c:GetWorld()
    if not valid(w) then discardWorld();return "Loading level" end
    if activeWorld and (not same(w,activeWorld) or not same(c,activeController)) then
        discardWorld();return "Loading level"
    end
    local allowed,kind=solo(w,c)
    if not allowed then
        if t.request then lastRequest=math.max(lastRequest,t.request) end
        restoreAll();pc=nil;return kind
    end
    local p=c.Pawn
    if not liveActor(p) or p:GetClass():GetFName():ToString()~="PlayerCharacter_C" then
        transition=true;settle=0
        if t.request then lastRequest=math.max(lastRequest,t.request) end
        if activeWorld then
            menuInput(c,{gameActive=t.gameActive})
            safe("time",function() release("time") end)
            safe("HUD",function() release("bShowHUD") end)
            discardWorld()
        end
        return "Waiting for the robber"
    end
    if activePawn and not same(p,activePawn) then
        transition=true;settle=0
        if t.request then lastRequest=math.max(lastRequest,t.request) end
        menuInput(c,{gameActive=t.gameActive})
        safe("time",function() release("time") end)
        safe("HUD",function() release("bShowHUD") end)
        discardWorld();return "Waiting for the robber"
    end
    if p.Health<=0 or try(function() return p["Downed?"] end)==true then
        transition=true;settle=0
        if t.request then lastRequest=math.max(lastRequest,t.request) end
        if activePawn then menuInput(c,{gameActive=t.gameActive});restoreAll() end
        return "Waiting for respawn"
    end
    -- The old pawn can still look valid while a level restart is pending.
    -- Suspend writes before travel, then require a stable new pawn.
    local pause=try(function() return p.PauseWidget end)
    local paused=valid(pause) and try(function() return pause:IsInViewport() and pause:IsVisible() end)
    local restarting=try(function() return c.RestartVotes:GetArrayNum()>0 end)
    if paused or restarting or try(function() return game:IsGamePaused(w) end) then
        if activePawn then restoreAll() end
        transition=true;settle=0
        if t.request then lastRequest=math.max(lastRequest,t.request) end
        return "Heist paused"
    end
    if transition then
        if t.request then lastRequest=math.max(lastRequest,t.request) end
        if settle~=p:GetAddress() then
            settle=p:GetAddress()
            return "Waiting for the robber"
        end
        transition=false
    end
    activePawn,activeWorld,activeController=p,w,c
    menuInput(c,t)
    local stats=""
    if measure then pcall(function()
        local vel=p:GetVelocity()
        stats=string.format("\nHP %d / %d    |    %.1f m/s    |    %.1f ms game time",
            fall and fall.hp or p.Health,p.MaxHealth,math.sqrt(vel.X*vel.X+vel.Y*vel.Y)/100,1000*game:GetWorldDeltaSeconds(w))
    end) end
    local m=p.CharacterMovement
    if not valid(m) then restoreAll();return "Waiting for movement" end
    updateHeist(t,w,p)
    safe("model",function() updatePose(t,p,w) end)
    if t.third==1 or t.spin==1 or t.backwards==1 or view or saved.viewBody or saved.viewArmor or saved.viewMask or saved.poseTick then
        safe("camera and body",function() thirdPerson(t,p,c) end)
    end
    locomotion(t,c,p,m)
    multiplier(m,"MaxWalkSpeed",t.speed)
    multiplier(m,"MaxWalkSpeedCrouched",t.crouch)
    multiplier(m,"JumpZVelocity",t.jump)
    field(m,"AirControl",t.air==1 and 1 or nil,0,1,0,false)
    if t.air==1 then safe("air strafe",function() airSteer(t,c,m,w) end) end
    field(m,"GravityScale",t.gravity,0,3.40282346e38,1,true)
    field(p,"JumpMaxCount",t.infiniteJump==1 and 2147483647 or nil,1,2147483647,1,false)
    if t.hideHud==1 or saved.bShowHUD then safe("HUD",function()
        flag(c:GetHUD(),"bShowHUD",t.hideHud==1,false)
    end) end
    if t.hideHud==1 or saved.widgetHUD then safe("HUD widget",function()
        local ui=p.HUDUI
        apply("widgetHUD",ui,t.hideHud==1 and valid(ui),function() return 0 end,
            function(x) return x:GetRenderOpacity() end,function(x,v) x:SetRenderOpacity(v) end)
    end) end
    protect(t,p,m)
    if t.heal==1 then safe("health",function()
        if p.Health>0 and p.Health<p.MaxHealth then p.Health=p.MaxHealth end
    end) end
    local f=t.fov
    local custom=f and f>=1 and f<180
    field(p,"StartFOV",custom and f or nil,1,180,0,false)
    apply("FOV",p.Camera,custom,function() return f end,
        function(cam) return cam.FieldOfView end,function(cam,v) cam:SetFieldOfView(v) end)
    local rate=t.time
    apply("time",w,positive(rate) and rate~=1,function() return rate end,
        function(world) return game:GetGlobalTimeDilation(world) end,
        function(world,v) game:SetGlobalTimeDilation(world,v) end)
    local gun=p.HoldingGun
    local held=liveActor(gun)
    weapons(t,gun,held)
    local noRecoil=held and t.norecoil==1
    field(gun,"RecoilStrength",noRecoil and 0 or nil,0,0,1,false)
    field(gun,"GunKickMultiplier",noRecoil and 0 or nil,0,0,1,false)
    stopRecoil(p,c,gun,noRecoil,t.menuOpen==1)
    multiplier(gun,"CoolDownTime",held and t.interval)
    multiplier(gun,"CalculatedReloadTime",held and t.reload)
    local overlay=t.esp==1 and (t.guards==1 or t.police==1)
    local aiming=(t.aim==1 or t.silent==1 or t.wallbang==1) and held
    aimPoint,silentPoint=nil,nil
    if t.menuOpen~=1 and t.gameActive~=0 and (overlay or aiming or t.tracers==1 or t.doorAssist==1 or t.aim==1 or t.silent==1) then
        if overlay or aiming then
            safe("targets",function()
                if refresh<=0 then findEnemies(w) end
                refresh=refresh-1
            end)
        elseif #enemies>0 then clearEnemies() end
        if #traces>0 then safe("tracer age",function() ageTraces(t,w) end) end
        if aiming or t.tracers==1 then safe("aim",function() aimControls(t,c,p,w,gun,held) end)
        else previousShot=nil end
        frame=""
        safe("overlay",function() frame=sceneFrame(t,c,w,overlay) end)
        aimPoint,silentPoint=nil,nil
    else
        previousShot=nil;traces={};clearEnemies()
    end
    if t.refill==1 and held then safe("magazine",function()
        if gun.MagSize>0 and gun.BulletsLeft<gun.MagSize then gun.BulletsLeft=gun.MagSize end
        if shot then shot.bullets=gun.BulletsLeft end
    end) end
    -- Measurements go only to the diagnostics file.
    if measure then pcall(function()
        stats=stats..string.format("\nWalk %.1f   Crouch %.1f m/s   Jump %.1f m/s   FOV %.1f   Gravity %.2f   Time %.2fx",
            m.MaxWalkSpeed/100,m.MaxWalkSpeedCrouched/100,m.JumpZVelocity/100,
            p.Camera.FieldOfView,m.GravityScale,game:GetGlobalTimeDilation(w))
    end) end
    if measure and policeFilter then stats=stats.."\nPolice arrivals removed "..policeFilter.removed end
    local issues=#problems>0 and (" - unavailable: "..table.concat(problems,", "):sub(1,72)) or ""
    return "Solo active - "..kind..(held and " - firearm equipped" or " - no firearm")..issues..stats
end

-- The terminator lets a reader distinguish a completed empty scene from
-- a file in the middle of a write. Publish the current camera, not the last tick.
local lastFrame,unchanged=nil,0
local function publish(value)
    if value==lastFrame and (value=="" or unchanged<3) then unchanged=unchanged+1;return end
    local f=io.open(root.."esp.txt","wb")
    if not f then return end
    f:write(value.."\n#")
    f:close()
    lastFrame,unchanged=value,0
end
local cached,lastWrite,lastHeader,poll,skip=nil,0,nil,0,0
local loading=false
local function beginLevel()
    loading=true;transition=true;settle=0;reply=""
    if cached and cached.request then lastRequest=math.max(lastRequest,cached.request) end
    discardWorld()
    cached,lastHeader,lastWrite,poll,skip=nil,nil,0,0,0
    pcall(publish,"")
end
local function endLevel()
    discardWorld()
    loading=false
    skip=24
end
if type(RegisterLoadMapPreHook)=="function" and type(RegisterLoadMapPostHook)=="function" then
    local ok=pcall(RegisterLoadMapPostHook,endLevel)
    if ok then pcall(RegisterLoadMapPreHook,beginLevel) end
end
local function step()
    if loading then return end
    if skip>0 then skip=skip-1;return end
    local now=os.time()
    if poll<=0 then
        local ok,t=pcall(read)
        if ok and t then cached=t end
        poll=1
    else poll=poll-1 end
    local t=cached
    if t and math.abs(now-t.timestamp)>5 then t=nil;cached=nil end
    if (not t or t.enabled~=1 or t.protocol~=9) and not activePawn and not next(saved) then
        pc=nil;skip=3;poll=0
        if t and t.protocol~=9 then
            if now~=lastWrite then pcall(status,"Update menu");lastWrite=now end
        end
        pcall(publish,"")
        return
    end
    local measure=now~=lastWrite or not activePawn
    local result=update(t,measure)
    local header=result:match("^[^\n]+")
    if forceStatus or header~=lastHeader or now~=lastWrite then
        forceStatus=false
        -- Refresh measurements on the next tick after a state transition.
        pcall(status,result);lastHeader=header;lastWrite=measure and now or 0
    end
    pcall(publish,frame)
    if not activePawn then skip=transition and 6 or 3;poll=0
    elseif t.wallbang~=1 and t.doorAssist~=1 and t.tracers~=1 and t.invisible~=1 and t.aim~=1 and t.silent~=1 and t.third~=1 and t.spin~=1 and t.backwards~=1 and t.air~=1 and t.phones~=1 and t.noPolice~=1 and t.god~=1 and (t.esp~=1 or t.gameActive==0) and t.norecoil~=1 and t.protect~=1 and t.flight~=1 and t.bhop~=1 and t.steady~=1 then
        skip=1;poll=0
    end
end
local lastFailure
local function tick()
    local ok,err=pcall(step)
    if not ok then
        if lastFailure~=tostring(err) then
            lastFailure=tostring(err)
            print("[OARDitan] "..lastFailure.."\n")
        end
        pcall(restoreAll);discardWorld()
        pcall(publish,"");pcall(status,"Game API unavailable - see UE4SS log")
        lastHeader=nil;lastWrite=0;skip=4;poll=0
    end
    return false
end
-- One timer owns all UObject access, settings and snapshots. Never share
-- live engine wrappers between a background callback and a game callback.
local started=false
if EngineTickAvailable and type(LoopInGameThreadAfterFrames)=="function" then
    started=pcall(LoopInGameThreadAfterFrames,1,tick)
    if started then print("[OARDitan] v9 frame timer\n") end
end
if not started and type(LoopInGameThreadWithDelay)=="function" then
    started=pcall(LoopInGameThreadWithDelay,12,tick)
    if started then print("[OARDitan] v9 game timer\n") end
end
if not started then
    -- Older releases only have the async scheduler. Queue at most one
    -- game callback and retire a lost callback before accepting its successor.
    print("[OARDitan] v9 legacy game timer\n")
    local request,waiting=0,nil
    LoopAsync(16,function()
        local now=os.time()
        if waiting and now-waiting<2 then return false end
        waiting=now;request=request+1
        local id=request
        local ok=pcall(ExecuteInGameThread,function()
            if id~=request then return end
            tick()
            waiting=nil
        end)
        if not ok then waiting=nil end
        return false
    end)
end
