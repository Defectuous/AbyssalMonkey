; ==============================================================
; AbyssalMonkey.iss
; Abyssal Deadspace Automation Script
; Version 2.1
;
; FLOW (state machine in main):
;   IDLE      - UI open, waiting for Start (refresh requests serviced here)
;   DOCKED    - mod_DockPrep: empty cargo, repair, ammo, filament, drones, booster
;   UNDOCK    - nav_Undock (waits for local to be safe first)
;   WARP      - nav_WarpToBookmark to the abyss site bookmark (verified arrival)
;   ACTIVATE  - abyss_Enter: local/HP check, booster, filament, trace, jump (verified)
;   ABYSS     - abyss_Run: abyss_Room per pocket until the Origin Conduit is used
;   RETURN    - nav_DockHome (verified docked, retries)
;   FAULT     - safety path: get docked if possible, then stop
;
; STOP button: finishes the current run, docks, then stops (never strands the ship).
;
; BOOSTER TIMING: ISXEVE cannot read active booster status -- there is no API for
;   active boosters or their remaining duration (only item:ConsumeBooster exists).
;   The script therefore tracks timing itself: when it consumes <BoosterName> it
;   stores LastBoosterTime (UNIX seconds) in the config XML and re-doses once
;   BoosterMinutes have elapsed. Leave BoosterName empty to disable.
;
; UI: AbyssalMonkey_UI.json (LGUI2, must be in same directory as this script)
; CONFIG: Saved to <CharName>_AM.xml in the same directory
; ==============================================================


; ==============================================================
; OBJECT: ItemList -- backing store for a combobox (itemsBinding JSON)
; ==============================================================
objectdef obj_ItemList
{
    variable index:string Names
    variable string JSON = "[]"

    method Clear()
    {
        Names:Clear
        JSON:Set["[]"]
    }

    member:bool Has(string itemName)
    {
        variable int i
        for (i:Set[1]; ${i} <= ${Names.Used}; i:Inc)
        {
            if ${Names[${i}].Equal["${itemName~}"]}
                return TRUE
        }
        return FALSE
    }

    method Add(string itemName)
    {
        if !${itemName.NotNULLOrEmpty}
            return
        if ${This.Has["${itemName~}"]}
            return
        Names:Insert["${itemName~}"]
    }

    method Rebuild()
    {
        variable int i
        variable string s = "["
        for (i:Set[1]; ${i} <= ${Names.Used}; i:Inc)
        {
            if ${i} > 1
                s:Concat[","]
            s:Concat["{\"type\":\"textblock\",\"text\":\"${Names[${i}].Escape~}\"}"]
        }
        s:Concat["]"]
        JSON:Set["${s~}"]
    }
}


; ==============================================================
; OBJECT: Config -- all user settings + validated load/save
; ==============================================================
objectdef obj_Config
{
    variable string File = ""
    ; Signature of the last saved/loaded values (auto-save compares against it)
    variable string SavedSig = ""
    variable int DirtySinceMs = 0

    ; Abyssal site
    variable string Filament    = "Fierce Exotic Filament"
    variable string BMAbyss     = "Site"
    variable string BMHome      = "Home"

    ; Ammo
    variable string Ammo        = "Scourge Fury Light Missile"
    variable int    AmmoAmt     = 3000
    variable int    AmmoRange   = 30000

    ; Drones
    variable string Drones      = "Vespa II"
    variable int    DroneRange  = 80000

    ; Module slots (HiSlot0-7, MedSlot0-7, LoSlot0-7; blank = not used)
    variable string WeaponSlot  = "HiSlot0"
    variable string PropSlot    = "MedSlot0"
    variable string Hard1Slot   = "MedSlot1"
    variable string Hard2Slot   = ""

    ; Targeting (comma-separated name substrings)
    variable string PriorityTargets   = "Starving,Renewing,Anchoring,Tangling,Blinding"
    variable string IgnoreTargets     = "Vila Swarmer"
    variable string DroneAvoidTargets = "Vila Swarmer,Deviant Automata Suppressor"
    variable bool   BroadTargeting    = TRUE

    ; Run / safety
    variable int    MaxRuns            = 0
    variable int    MinShieldPct       = 30
    variable int    MinArmorPct        = 50
    variable int    CacheOrbitDistance = 10000
    variable int    SkipLootAfterMin   = 17

    ; Booster timing (client-side; BoosterName empty = disabled)
    variable string BoosterName     = ""
    variable int    BoosterMinutes  = 30
    variable int64  LastBoosterTime = 0

    ; Options
    variable bool   Disable3D   = TRUE

    ; ---- validated readers ------------------------------------
    member:string ReadStr(string key, string def)
    {
        variable string v
        if !${LavishSettings[AbyssalMonkey].FindSetting[${key}](exists)}
            return "${def~}"
        v:Set["${LavishSettings[AbyssalMonkey].FindSetting[${key}]~}"]
        if !${v.NotNULLOrEmpty}
            return "${def~}"
        return "${v~}"
    }

    member:int ReadInt(string key, int def, int minVal, int maxVal)
    {
        variable string v
        if !${LavishSettings[AbyssalMonkey].FindSetting[${key}](exists)}
            return ${def}
        v:Set["${LavishSettings[AbyssalMonkey].FindSetting[${key}]~}"]
        if !${v.NotNULLOrEmpty}
            return ${def}
        if !${ISXEVE.IsNumeric[${v}]}
            return ${def}
        if ${v} < ${minVal} || ${v} > ${maxVal}
            return ${def}
        return ${v}
    }

    member:bool ReadBool(string key, bool def)
    {
        variable string v
        if !${LavishSettings[AbyssalMonkey].FindSetting[${key}](exists)}
            return ${def}
        v:Set["${LavishSettings[AbyssalMonkey].FindSetting[${key}]~}"]
        if ${v.Equal[TRUE]} || ${v.Equal[1]}
            return TRUE
        if ${v.Equal[FALSE]} || ${v.Equal[0]}
            return FALSE
        return ${def}
    }

    ; Not named Initialize on purpose: Initialize is auto-run at object creation,
    ; which would happen before ISXEVE is ready.
    method Load()
    {
        variable string v

        File:Set["${Script.CurrentDirectory}/${Me.Name}_AM.xml"]
        if ${LavishSettings[AbyssalMonkey](exists)}
            LavishSettings[AbyssalMonkey]:Remove
        LavishSettings:AddSet[AbyssalMonkey]
        ; Import silently does nothing if the file does not exist yet
        LavishSettings[AbyssalMonkey]:Import["${File~}"]

        Filament:Set["${This.ReadStr[Filament,"${Filament~}"]~}"]
        BMAbyss:Set["${This.ReadStr[BMAbyss,"${BMAbyss~}"]~}"]
        BMHome:Set["${This.ReadStr[BMHome,"${BMHome~}"]~}"]
        Ammo:Set["${This.ReadStr[Ammo,"${Ammo~}"]~}"]
        AmmoAmt:Set[${This.ReadInt[AmmoAmt,${AmmoAmt},0,1000000]}]
        AmmoRange:Set[${This.ReadInt[AmmoRange,${AmmoRange},1000,300000]}]
        Drones:Set["${This.ReadStr[Drones,"${Drones~}"]~}"]
        DroneRange:Set[${This.ReadInt[DroneRange,${DroneRange},1000,300000]}]
        PriorityTargets:Set["${This.ReadStr[PriorityTargets,"${PriorityTargets~}"]~}"]
        IgnoreTargets:Set["${This.ReadStr[IgnoreTargets,"${IgnoreTargets~}"]~}"]
        DroneAvoidTargets:Set["${This.ReadStr[DroneAvoidTargets,"${DroneAvoidTargets~}"]~}"]
        BroadTargeting:Set[${This.ReadBool[BroadTargeting,${BroadTargeting}]}]
        MaxRuns:Set[${This.ReadInt[MaxRuns,${MaxRuns},0,100000]}]
        MinShieldPct:Set[${This.ReadInt[MinShieldPct,${MinShieldPct},0,100]}]
        MinArmorPct:Set[${This.ReadInt[MinArmorPct,${MinArmorPct},0,100]}]
        CacheOrbitDistance:Set[${This.ReadInt[CacheOrbitDistance,${CacheOrbitDistance},0,100000]}]
        SkipLootAfterMin:Set[${This.ReadInt[SkipLootAfterMin,${SkipLootAfterMin},1,20]}]
        BoosterName:Set["${This.ReadStr[BoosterName,"${BoosterName~}"]~}"]
        BoosterMinutes:Set[${This.ReadInt[BoosterMinutes,${BoosterMinutes},1,1440]}]
        v:Set["${This.ReadStr[LastBoosterTime,"0"]~}"]
        if ${ISXEVE.IsNumeric[${v}]}
            LastBoosterTime:Set[${v}]
        Disable3D:Set[${This.ReadBool[Disable3D,${Disable3D}]}]

        ; "NULL" written by v2.0 must never come back as a slot / name
        if ${BoosterName.Equal[NULL]}
            BoosterName:Set[""]
        SavedSig:Set["${This.Signature~}"]
    }

    ; Every persisted value in one string (module slots are not saved: detected from the fitting)
    member:string Signature()
    {
        return "${Filament~}|${BMAbyss~}|${BMHome~}|${Ammo~}|${AmmoAmt}|${AmmoRange}|${Drones~}|${DroneRange}|${PriorityTargets~}|${IgnoreTargets~}|${DroneAvoidTargets~}|${BroadTargeting}|${MaxRuns}|${MinShieldPct}|${MinArmorPct}|${CacheOrbitDistance}|${SkipLootAfterMin}|${BoosterName~}|${BoosterMinutes}|${LastBoosterTime}|${Disable3D}"
    }

    ; Save once values have been unchanged for ~1s after an edit (no ISXEVE calls: atom-safe)
    method AutoSave()
    {
        if ${This.Signature.Equal["${SavedSig~}"]}
        {
            DirtySinceMs:Set[0]
            return
        }
        if ${DirtySinceMs} == 0
        {
            DirtySinceMs:Set[${LavishScript.RunningTime}]
            return
        }
        if ${Math.Calc[${LavishScript.RunningTime}-${DirtySinceMs}]} < 1000
            return
        This:Save
        AM_UI:Log["Settings saved."]
    }

    method Put(string key, string value)
    {
        LavishSettings[AbyssalMonkey]:AddSetting[${key},"${value~}"]
    }

    method Save()
    {
        if !${File.NotNULLOrEmpty}
            return
        if ${LavishSettings[AbyssalMonkey](exists)}
            LavishSettings[AbyssalMonkey]:Remove
        LavishSettings:AddSet[AbyssalMonkey]
        This:Put[Filament,"${Filament~}"]
        This:Put[BMAbyss,"${BMAbyss~}"]
        This:Put[BMHome,"${BMHome~}"]
        This:Put[Ammo,"${Ammo~}"]
        This:Put[AmmoAmt,${AmmoAmt}]
        This:Put[AmmoRange,${AmmoRange}]
        This:Put[Drones,"${Drones~}"]
        This:Put[DroneRange,${DroneRange}]
        This:Put[PriorityTargets,"${PriorityTargets~}"]
        This:Put[IgnoreTargets,"${IgnoreTargets~}"]
        This:Put[DroneAvoidTargets,"${DroneAvoidTargets~}"]
        This:Put[BroadTargeting,${BroadTargeting}]
        This:Put[MaxRuns,${MaxRuns}]
        This:Put[MinShieldPct,${MinShieldPct}]
        This:Put[MinArmorPct,${MinArmorPct}]
        This:Put[CacheOrbitDistance,${CacheOrbitDistance}]
        This:Put[SkipLootAfterMin,${SkipLootAfterMin}]
        This:Put[BoosterName,"${BoosterName~}"]
        This:Put[BoosterMinutes,${BoosterMinutes}]
        This:Put[LastBoosterTime,${LastBoosterTime}]
        This:Put[Disable3D,${Disable3D}]
        LavishSettings[AbyssalMonkey]:Export["${File~}"]
        SavedSig:Set["${This.Signature~}"]
        DirtySinceMs:Set[0]
    }

    ; Returns "" when the config is usable, otherwise a description of the problem
    member:string ValidationError()
    {
        if !${Filament.NotNULLOrEmpty}
            return "Filament is not set."
        if !${BMAbyss.NotNULLOrEmpty}
            return "Abyss site bookmark is not set."
        if !${BMHome.NotNULLOrEmpty}
            return "Home bookmark is not set."
        if ${DroneRange} <= 0
            return "Drone range must be > 0."
        if ${WeaponSlot.NotNULLOrEmpty} && ${AmmoRange} <= 0
            return "Ammo range must be > 0 when a weapon slot is set."
        if !${This.SlotOK["${WeaponSlot~}"]}
            return "Weapon slot '${WeaponSlot}' is not a valid slot name (HiSlot0..7, MedSlot0..7, LoSlot0..7)."
        if !${This.SlotOK["${PropSlot~}"]}
            return "Prop slot '${PropSlot}' is not a valid slot name."
        if !${This.SlotOK["${Hard1Slot~}"]}
            return "Hardener 1 slot '${Hard1Slot}' is not a valid slot name."
        if !${This.SlotOK["${Hard2Slot~}"]}
            return "Hardener 2 slot '${Hard2Slot}' is not a valid slot name."
        if ${BoosterName.NotNULLOrEmpty} && ${BoosterMinutes} <= 0
            return "Booster minutes must be > 0 when a booster is set."
        return ""
    }

    ; Blank is OK (slot unused); otherwise must look like HiSlotN / MedSlotN / LoSlotN
    member:bool SlotOK(string slot)
    {
        if !${slot.NotNULLOrEmpty}
            return TRUE
        if ${slot.Left[6].Equal[HiSlot]} && ${slot.Length} == 7
            return TRUE
        if ${slot.Left[7].Equal[MedSlot]} && ${slot.Length} == 8
            return TRUE
        if ${slot.Left[6].Equal[LoSlot]} && ${slot.Length} == 7
            return TRUE
        return FALSE
    }

    ; ---- booster timer (pure arithmetic, atom-safe) -----------
    member:bool BoosterEnabled()
    {
        if ${BoosterName.NotNULLOrEmpty} && ${BoosterMinutes} > 0
            return TRUE
        return FALSE
    }

    ; Seconds until the next dose (<= 0 means due now)
    member:int64 BoosterSecondsLeft()
    {
        if !${This.BoosterEnabled}
            return 0
        if ${LastBoosterTime} <= 0
            return 0
        return ${Math.Calc64[${LastBoosterTime}+(${BoosterMinutes}*60)-${Time.Timestamp}]}
    }

    ; Short form for the top status line
    member:string BoosterShort()
    {
        variable int64 left
        if !${This.BoosterEnabled}
            return "off"
        left:Set[${This.BoosterSecondsLeft}]
        if ${left} <= 0
            return "due"
        return "${Math.Calc64[(${left}+59)/60]}m"
    }

    member:string BoosterStatus()
    {
        variable int64 left
        if !${This.BoosterEnabled}
            return "Booster: disabled"
        left:Set[${This.BoosterSecondsLeft}]
        if ${left} <= 0
            return "Booster: due now (${BoosterName})"
        return "Booster: next dose in ${Math.Calc64[${left}/60]}m ${Math.Calc64[${left}%60]}s"
    }
}


; ==============================================================
; OBJECT: UI -- LGUI2 window controller.
; Every method here is atom-safe (no call / wait). Anything that needs
; to wait is requested through a flag and serviced by ui_Service().
; ==============================================================
objectdef obj_UI
{
    variable bool IsLoaded = FALSE
    variable string PackageFile = ""

    ; Combobox backing lists
    variable obj_ItemList FilamentList
    variable obj_ItemList AmmoList
    variable obj_ItemList DroneList
    variable obj_ItemList BoosterList
    variable obj_ItemList BookmarkList

    ; Control flags (read by main)
    variable bool Running         = FALSE
    variable bool StopRequested   = FALSE
    variable bool Quit            = FALSE
    variable bool QuitAfterStop   = FALSE
    variable bool PendingItems     = FALSE
    variable bool PendingBookmarks = FALSE
    variable bool PendingSuggest   = FALSE
    variable bool PendingStart     = FALSE
    ; Combobox lists on tabs that are not shown may not exist yet; selection is retried
    variable bool PendingSelect    = FALSE
    variable int  SelectRetries    = 0

    ; Status / stats
    variable string State      = "IDLE"
    variable int    RunsCompleted = 0
    variable int    RoomsCleared  = 0
    variable int    Faults        = 0
    variable int    LastRunSec    = 0
    variable int    TotalRunSec   = 0
    variable int    AbyssStartMs  = 0
    variable bool   InAbyss       = FALSE

    method Load()
    {
        PackageFile:Set["${Script.CurrentDirectory}/AbyssalMonkey_UI.json"]
        ; Force a clean reload in case a prior script run left the package loaded.
        LGUI2:UnloadPackageFile["${PackageFile~}"]
        LGUI2:LoadPackageFile["${PackageFile~}"]
        IsLoaded:Set[TRUE]
        FilamentList:Add["${AM_Config.Filament~}"]
        FilamentList:Rebuild
        AmmoList:Add["${AM_Config.Ammo~}"]
        AmmoList:Rebuild
        DroneList:Add["${AM_Config.Drones~}"]
        DroneList:Rebuild
        BoosterList:Add["(none)"]
        BoosterList:Add["${AM_Config.BoosterName~}"]
        BoosterList:Rebuild
        BookmarkList:Add["${AM_Config.BMAbyss~}"]
        BookmarkList:Add["${AM_Config.BMHome~}"]
        BookmarkList:Rebuild
        PendingItems:Set[TRUE]
        PendingBookmarks:Set[TRUE]
    }

    ; Auto-run when the object is destroyed (script end)
    method Shutdown()
    {
        if ${IsLoaded}
        {
            LGUI2:UnloadPackageFile["${PackageFile~}"]
            IsLoaded:Set[FALSE]
        }
    }

    ; Append a line to the in-window log (trimmed to ~100 lines) and echo to console
    method Log(string msg)
    {
        variable string cur
        variable int firstNewline

        echo [AbyssalMonkey] ${msg~}
        if !${IsLoaded}
            return
        if !${LGUI2.Element[am_log](exists)}
            return
        cur:Set["${LGUI2.Element[am_log].Text~}"]
        if ${cur.Count["\n"]} > 100
        {
            firstNewline:Set[${cur.Find["\n"]}]
            if ${firstNewline} > 0
                cur:Set["${cur.Right[-${firstNewline}]~}"]
        }
        LGUI2.Element[am_log]:SetText["${cur~}\n${Time.Time24} ${msg~}"]
    }

    member:string StatsText()
    {
        variable string s
        variable int avg = 0
        if ${RunsCompleted} > 0
            avg:Set[${Math.Calc[${TotalRunSec}/${RunsCompleted}].Int}]
        s:Set["State: ${State} | Runs ${RunsCompleted}"]
        if ${AM_Config.MaxRuns} > 0
            s:Concat[" / ${AM_Config.MaxRuns}"]
        s:Concat[" | Rooms ${RoomsCleared} | Last ${LastRunSec}s | Avg ${avg}s | Faults ${Faults}"]
        if ${InAbyss} && ${AbyssStartMs} > 0
            s:Concat[" | Abyss: ${Math.Calc[(${LavishScript.RunningTime}-${AbyssStartMs})/1000].Int}s"]
        s:Concat[" | Booster: ${AM_Config.BoosterShort}"]
        return "${s~}"
    }

    ; ---- combobox selection handlers ---------------------------
    member:string ComboText(string elementName)
    {
        if !${LGUI2.Element[${elementName}](exists)}
            return ""
        if !${LGUI2.Element[${elementName}].SelectedItem(exists)}
            return ""
        return "${LGUI2.Element[${elementName}].SelectedItem.Data.Get[text]~}"
    }

    method OnFilamentSelected()
    {
        if ${This.ComboText[am_filament].NotNULLOrEmpty}
            AM_Config.Filament:Set["${This.ComboText[am_filament]~}"]
    }
    method OnAbyssBMSelected()
    {
        if ${This.ComboText[am_bmabyss].NotNULLOrEmpty}
            AM_Config.BMAbyss:Set["${This.ComboText[am_bmabyss]~}"]
    }
    method OnHomeBMSelected()
    {
        if ${This.ComboText[am_bmhome].NotNULLOrEmpty}
            AM_Config.BMHome:Set["${This.ComboText[am_bmhome]~}"]
    }
    method OnAmmoSelected()
    {
        if ${This.ComboText[am_ammo].NotNULLOrEmpty}
            AM_Config.Ammo:Set["${This.ComboText[am_ammo]~}"]
    }
    method OnDronesSelected()
    {
        if ${This.ComboText[am_drones].NotNULLOrEmpty}
            AM_Config.Drones:Set["${This.ComboText[am_drones]~}"]
    }
    method OnBoosterSelected()
    {
        if !${This.ComboText[am_booster].NotNULLOrEmpty}
            return
        if ${This.ComboText[am_booster].Equal["(none)"]}
            AM_Config.BoosterName:Set[""]
        else
            AM_Config.BoosterName:Set["${This.ComboText[am_booster]~}"]
    }

    ; ---- buttons -----------------------------------------------
    method OnRefreshItems()
    {
        PendingItems:Set[TRUE]
        This:Log["Item refresh queued."]
    }

    method OnRefreshBookmarks()
    {
        PendingBookmarks:Set[TRUE]
        This:Log["Bookmark refresh queued."]
    }

    method OnSuggestRange()
    {
        PendingSuggest:Set[TRUE]
    }

    method OnResetBooster()
    {
        AM_Config.LastBoosterTime:Set[0]
        AM_Config:Save
        This:Log["Booster timer reset - a dose is due at the next check."]
    }

    ; UI thread: never call ISXEVE here - ui_Service detects slots, validates and starts
    method OnStart()
    {
        if ${Running}
        {
            This:Log["Already running!"]
            return
        }
        PendingStart:Set[TRUE]
    }

    method OnStop()
    {
        if !${Running}
        {
            This:Log["Not running."]
            return
        }
        StopRequested:Set[TRUE]
        This:Log["Stop requested - will finish the current run, dock, then stop."]
    }

    method OnWindowClose()
    {
        if ${Running}
        {
            StopRequested:Set[TRUE]
            QuitAfterStop:Set[TRUE]
            This:Log["Window close: finishing the current run, docking, then ending the script."]
        }
        else
        {
            Quit:Set[TRUE]
        }
    }
}


; ==============================================================
; OBJECT: Ship helpers -- module control (atom-safe, no waits)
; ==============================================================
objectdef obj_Ship
{
    member:bool ModuleUsable(string slot)
    {
        if !${slot.NotNULLOrEmpty}
            return FALSE
        if !${MyShip.Module[${slot}](exists)}
            return FALSE
        if !${MyShip.Module[${slot}].IsOnline}
            return FALSE
        return TRUE
    }

    ; ---- slot auto-detection (no waits: safe from methods/atoms) ----
    ; Classify a fitted module's item group: "weapon", "prop", "hardener" or ""
    member:string SlotKind(string grp)
    {
        if !${grp.NotNULLOrEmpty}
            return ""
        if ${grp.Find["Missile Launcher"]} && !${grp.Find["Defender"]} && !${grp.Find["Bomb"]}
            return "weapon"
        if ${grp.Equal["Energy Weapon"]} || ${grp.Equal["Hybrid Weapon"]} || ${grp.Equal["Projectile Weapon"]} || ${grp.Equal["Precursor Weapon"]} || ${grp.Equal["Vorton Projector"]}
            return "weapon"
        if ${grp.Equal["Propulsion Module"]}
            return "prop"
        if ${grp.Equal["Shield Hardener"]} || ${grp.Equal["Armor Hardener"]} || ${grp.Equal["Armor Resistance Shift Hardener"]}
            return "hardener"
        return ""
    }

    ; TRUE if the slot holds a fitted module of the given kind
    member:bool SlotMatches(string slot, string kind)
    {
        if !${slot.NotNULLOrEmpty}
            return FALSE
        if !${MyShip.Module[${slot}](exists)}
            return FALSE
        return ${This.SlotKind["${MyShip.Module[${slot}].ToItem.Group~}"].Equal["${kind~}"]}
    }

    member:string SlotDesc(string slot)
    {
        if !${slot.NotNULLOrEmpty}
            return "none"
        return "${slot~} (${MyShip.Module[${slot}].ToItem.Name~})"
    }

    ; Fill WeaponSlot / PropSlot / Hard1Slot / Hard2Slot from the active ship's fitting.
    ; overwrite=FALSE: keep saved slots that still hold the right kind of module, fill the rest.
    ; overwrite=TRUE : replace everything with what is fitted now.
    method DetectSlots(bool overwrite)
    {
        variable index:module mods
        variable index:string hards
        variable int i
        variable string grp
        variable string slot
        variable string kind
        variable string weapon = ""
        variable string prop = ""
        variable string h1 = ""
        variable string h2 = ""

        MyShip:GetModules[mods]
        if ${mods.Used} <= 0
        {
            AM_UI:Log["Slot detect: no fitted modules found (in a capsule?) - slots left unchanged."]
            return
        }

        for (i:Set[1]; ${i} <= ${mods.Used}; i:Inc)
        {
            grp:Set["${mods.Get[${i}].ToItem.Group~}"]
            slot:Set["${mods.Get[${i}].ToItem.Slot~}"]
            kind:Set["${This.SlotKind["${grp~}"]}"]
            if !${kind.NotNULLOrEmpty}
                continue
            if !${AM_Config.SlotOK["${slot~}"]} || !${slot.NotNULLOrEmpty}
            {
                AM_UI:Log["Slot detect: skipped ${mods.Get[${i}].ToItem.Name~} - unexpected slot name '${slot~}'."]
                continue
            }
            if ${kind.Equal[weapon]} && !${weapon.NotNULLOrEmpty}
                weapon:Set["${slot~}"]
            elseif ${kind.Equal[prop]} && !${prop.NotNULLOrEmpty}
                prop:Set["${slot~}"]
            elseif ${kind.Equal[hardener]}
                hards:Insert["${slot~}"]
        }

        if ${overwrite} || !${This.SlotMatches["${AM_Config.WeaponSlot~}",weapon]}
            AM_Config.WeaponSlot:Set["${weapon~}"]
        if ${overwrite} || !${This.SlotMatches["${AM_Config.PropSlot~}",prop]}
            AM_Config.PropSlot:Set["${prop~}"]

        ; Hardeners: keep valid saved ones (unless overwriting), then fill gaps without duplicates
        if !${overwrite} && ${This.SlotMatches["${AM_Config.Hard1Slot~}",hardener]}
            h1:Set["${AM_Config.Hard1Slot~}"]
        if !${overwrite} && ${This.SlotMatches["${AM_Config.Hard2Slot~}",hardener]} && !${AM_Config.Hard2Slot.Equal["${h1~}"]}
            h2:Set["${AM_Config.Hard2Slot~}"]
        for (i:Set[1]; ${i} <= ${hards.Used}; i:Inc)
        {
            if ${hards.Get[${i}].Equal["${h1~}"]} || ${hards.Get[${i}].Equal["${h2~}"]}
                continue
            if !${h1.NotNULLOrEmpty}
                h1:Set["${hards.Get[${i}]~}"]
            elseif !${h2.NotNULLOrEmpty}
                h2:Set["${hards.Get[${i}]~}"]
        }
        AM_Config.Hard1Slot:Set["${h1~}"]
        AM_Config.Hard2Slot:Set["${h2~}"]

        AM_UI:Log["Slots: Weapon ${This.SlotDesc["${AM_Config.WeaponSlot~}"]} | Prop ${This.SlotDesc["${AM_Config.PropSlot~}"]} | Hard1 ${This.SlotDesc["${AM_Config.Hard1Slot~}"]} | Hard2 ${This.SlotDesc["${AM_Config.Hard2Slot~}"]}"]
    }

    method EnsureActive(string slot)
    {
        if !${This.ModuleUsable["${slot~}"]}
            return
        if ${MyShip.Module[${slot}].IsActive} || ${MyShip.Module[${slot}].IsDeactivating}
            return
        MyShip.Module[${slot}]:Activate
    }

    method EnsureInactive(string slot)
    {
        if !${This.ModuleUsable["${slot~}"]}
            return
        if ${MyShip.Module[${slot}].IsActive} && !${MyShip.Module[${slot}].IsDeactivating}
            MyShip.Module[${slot}]:Deactivate
    }

    method DefensiveOn()
    {
        This:EnsureActive["${AM_Config.PropSlot~}"]
        This:EnsureActive["${AM_Config.Hard1Slot~}"]
        This:EnsureActive["${AM_Config.Hard2Slot~}"]
    }

    method DefensiveOff()
    {
        This:EnsureInactive["${AM_Config.PropSlot~}"]
        This:EnsureInactive["${AM_Config.Hard1Slot~}"]
        This:EnsureInactive["${AM_Config.Hard2Slot~}"]
    }

    ; Set 3D display explicitly (never blind-toggle)
    method Set3D(bool wantOn)
    {
        if ${wantOn} && !${EVE.Is3DDisplayOn}
            EVE:Toggle3DDisplay
        if !${wantOn} && ${EVE.Is3DDisplayOn}
            EVE:Toggle3DDisplay
    }

    member:bool HPLow()
    {
        if ${AM_Config.MinShieldPct} > 0 && ${MyShip.ShieldPct} < ${AM_Config.MinShieldPct}
            return TRUE
        if ${AM_Config.MinArmorPct} > 0 && ${MyShip.ArmorPct} < ${AM_Config.MinArmorPct}
            return TRUE
        return FALSE
    }
}


; ==============================================================
; OBJECT: Targeting rules (atom-safe members)
; ==============================================================
objectdef obj_Targeting
{
    ; TRUE if name contains any token of a comma-separated list
    member:bool NameInList(string entName, string list)
    {
        variable int i
        variable string tok
        if !${list.NotNULLOrEmpty}
            return FALSE
        for (i:Set[1]; ${i} <= 30; i:Inc)
        {
            tok:Set["${list.Token[${i},","].Trim~}"]
            if !${tok.NotNULLOrEmpty}
                break
            if ${entName.Find["${tok~}"]}
                return TRUE
        }
        return FALSE
    }

    member:bool IsIgnored(string entName)
    {
        return ${This.NameInList["${entName~}","${AM_Config.IgnoreTargets~}"]}
    }

    member:bool IsPriority(string entName)
    {
        return ${This.NameInList["${entName~}","${AM_Config.PriorityTargets~}"]}
    }

    member:bool IsDroneAvoid(string entName)
    {
        return ${This.NameInList["${entName~}","${AM_Config.DroneAvoidTargets~}"]}
    }

    ; Active-target preference (lower = better):
    ;   1 priority in missile range, 2 any in missile range,
    ;   3 priority in drone range,   4 anything else (nearest wins)
    ; missileRange = 0 when no usable weapon is fitted.
    member:int Tier(int64 id, float missileRange)
    {
        variable float d
        variable bool prio
        if !${Entity[${id}](exists)}
            return 99
        d:Set[${Entity[${id}].Distance}]
        prio:Set[${This.IsPriority["${Entity[${id}].Name~}"]}]
        if ${missileRange} > 0 && ${d} <= ${missileRange}
        {
            if ${prio}
                return 1
            return 2
        }
        if ${prio} && ${d} <= ${AM_Config.DroneRange}
            return 3
        return 4
    }

    ; Hostile = known abyssal NPC group, or (BroadTargeting) any NPC of category
    ; Entity (11) whose group is not environmental. Name lists override.
    member:bool IsHostile(int64 id)
    {
        variable string n
        variable string g
        if !${Entity[${id}](exists)}
            return FALSE
        n:Set["${Entity[${id}].Name~}"]
        g:Set["${Entity[${id}].Group~}"]
        if ${This.IsIgnored["${n~}"]}
            return FALSE
        if ${n.Find["Bioadaptive Cache"]} || ${n.Find["Conduit"]} || ${n.Find["Abyssal Trace"]}
            return FALSE
        if ${g.Equal["Abyssal Spaceship Entities"]} || ${g.Equal["Abyssal Drone Entities"]}
            return TRUE
        if ${AM_Config.BroadTargeting} && ${Entity[${id}].CategoryID} == 11 && ${Entity[${id}].IsNPC}
        {
            if ${g.Find[Environment]} || ${g.Find[Hazard]} || ${g.Find[Cloud]} || ${g.Find[Beacon]} || ${g.Find[Cache]} || ${g.Find[Wreck]}
                return FALSE
            return TRUE
        }
        return FALSE
    }
}


; ==============================================================
; GLOBAL STATE
; Globals (not script-scope) because LGUI2 bindings/handlers resolve them by name.
; Prefixed AM_ to avoid colliding with other bots' "Config" globals.
; ==============================================================
variable(global) obj_Config    AM_Config
variable(global) obj_UI        AM_UI
variable(global) obj_Ship      AM_Ship
variable(global) obj_Targeting AM_Target

; Script-scope scratch storage
variable(script) index:item   InvItems
variable(script) int64        FoundItemID = 0
variable(script) int          FoundItemQty = 0
variable(script) bool         RunEnteredAbyss = FALSE
variable(script) int          RunStartMs = 0
variable(script) bool         LowHPWarned = FALSE


; ==============================================================
; ATEXIT -- unload UI, restore 3D (atom: no waits)
; ==============================================================
atom atexit()
{
    if !${AM_Config.Signature.Equal["${AM_Config.SavedSig~}"]}
        AM_Config:Save
    if ${AM_Config.Disable3D} && !${EVE.Is3DDisplayOn}
        EVE:Toggle3DDisplay
    AM_UI:Shutdown
}


; ==============================================================
; HELPER: elapsed time
; ==============================================================
function:int helper_ElapsedSec(int startMs)
{
    return ${Math.Calc[(${LavishScript.RunningTime}-${startMs})/1000].Int}
}


; ==============================================================
; HELPER: modal confirmation ("Are you sure...?")
; Returns TRUE if a modal was found and confirmed.
; ==============================================================
function:bool helper_ConfirmModal(int waitDeci)
{
    wait ${waitDeci} ${EVEWindow[byName,modal](exists)}
    if ${EVEWindow[byName,modal](exists)}
    {
        EVEWindow[byName,modal]:ClickButtonYes
        wait 10
        if ${EVEWindow[byName,modal](exists)}
            EVEWindow[byName,modal]:ClickButtonOK
        wait 5
        return TRUE
    }
    return FALSE
}


; ==============================================================
; HELPER: LOCAL SAFETY
; ==============================================================

; Returns -1 if the pilot is hostile (any negative standing, criminal or suspect), else 0
function:int helper_PilotStanding(int64 charID)
{
    if !${Local[${charID}](exists)}
        return 0
    if ${Local[${charID}].IsCriminal} || ${Local[${charID}].IsSuspect}
        return -1
    if ${Local[${charID}].Standing.MeToPilot} < 0 || ${Local[${charID}].Standing.MeToCorp} < 0
        return -1
    if ${Local[${charID}].Standing.CorpToPilot} < 0 || ${Local[${charID}].Standing.CorpToCorp} < 0 || ${Local[${charID}].Standing.CorpToAlliance} < 0
        return -1
    if ${Local[${charID}].Standing.AllianceToPilot} < 0 || ${Local[${charID}].Standing.AllianceToCorp} < 0 || ${Local[${charID}].Standing.AllianceToAlliance} < 0
        return -1
    return 0
}

; TRUE if nobody hostile is in local
function:bool helper_IsLocalSafe()
{
    variable index:pilot pilots
    variable int i

    EVE:GetLocalPilots[pilots]
    for (i:Set[1]; ${i} <= ${pilots.Used}; i:Inc)
    {
        if ${pilots.Get[${i}].CharID} == ${Me.CharID}
            continue
        call helper_PilotStanding ${pilots.Get[${i}].CharID}
        if ${Return} < 0
        {
            AM_UI:Log["Hostile in local: ${pilots.Get[${i}].Name~}"]
            return FALSE
        }
    }
    return TRUE
}

; Blocks (max 60 min) until local is clear. Returns FALSE on stop/timeout.
function:bool helper_WaitLocalSafe()
{
    variable int startMs = ${LavishScript.RunningTime}

    call helper_IsLocalSafe
    while !${Return}
    {
        if ${AM_UI.StopRequested}
            return FALSE
        call helper_ElapsedSec ${startMs}
        if ${Return} > 3600
        {
            AM_UI:Log["Local stayed unsafe for 60 minutes - giving up."]
            return FALSE
        }
        AM_UI:Log["Local unsafe - waiting..."]
        wait ${Math.Calc[600+${Math.Rand[100]}].Int}
        call helper_IsLocalSafe
    }
    return TRUE
}


; ==============================================================
; HELPER: INVENTORY
; ==============================================================
function:bool inv_Open()
{
    if !${EVEWindow[Inventory](exists)}
    {
        EVE:Execute[OpenInventory]
        wait 50 ${EVEWindow[Inventory](exists)}
    }
    return ${EVEWindow[Inventory](exists)}
}

; Name of the docked item-hangar child (station or Upwell structure)
; Station / Upwell item hangar child of the inventory window. Right after a client
; (re)start the inventory tree is not built yet, so wait up to ~6s for it.
; Returns "" (and logs the children it can see) if no hangar child is found.
function:string inv_HangarChild()
{
    variable index:eveinvchildwindow children
    variable string seen = ""
    variable int i
    variable int tries

    call inv_Open
    if !${Return}
    {
        AM_UI:Log["WARNING: inventory window could not be opened - station hangar not read."]
        return ""
    }
    for (tries:Set[1]; ${tries} <= 12; tries:Inc)
    {
        if ${EVEWindow[Inventory].ChildWindow[${Me.StationID},StationItems](exists)} || ${EVEWindow[Inventory].ChildWindow[StationItems](exists)}
            return "StationItems"
        if ${EVEWindow[Inventory].ChildWindow[StructureItemHangar](exists)}
            return "StructureItemHangar"
        wait 5
    }

    EVEWindow[Inventory]:GetChildren[children]
    for (i:Set[1]; ${i} <= ${children.Used}; i:Inc)
        seen:Concat["${children.Get[${i}].Name~} "]
    AM_UI:Log["WARNING: station item hangar not found in the inventory window. Children seen: ${seen~}- click Item hangar in the inventory once, then Refresh."]
    return ""
}

; Load InvItems from an inventory child (primed with MakeActive per the QuickReference)
function:bool inv_LoadChild(string childName)
{
    InvItems:Clear
    call inv_Open
    if !${Return}
        return FALSE
    if !${EVEWindow[Inventory].ChildWindow[${childName}](exists)}
        return FALSE
    EVEWindow[Inventory].ChildWindow[${childName}]:MakeActive
    wait 10
    EVEWindow[Inventory].ChildWindow[${childName}]:GetItems[InvItems]
    return TRUE
}

; Finds the first stack named itemName in a child. Sets FoundItemID / FoundItemQty.
; Returns the index into InvItems, or 0 if not found.
function:int inv_Find(string childName, string itemName)
{
    variable int i
    FoundItemID:Set[0]
    FoundItemQty:Set[0]
    call inv_LoadChild "${childName~}"
    if !${Return}
        return 0
    for (i:Set[1]; ${i} <= ${InvItems.Used}; i:Inc)
    {
        if ${InvItems.Get[${i}].Name.Equal["${itemName~}"]}
        {
            FoundItemID:Set[${InvItems.Get[${i}].ID}]
            FoundItemQty:Set[${InvItems.Get[${i}].Quantity}]
            return ${i}
        }
    }
    return 0
}

; Total quantity of itemName across all stacks in a child
function:int inv_Count(string childName, string itemName)
{
    variable int i
    variable int total = 0
    call inv_LoadChild "${childName~}"
    if !${Return}
        return 0
    for (i:Set[1]; ${i} <= ${InvItems.Used}; i:Inc)
    {
        if ${InvItems.Get[${i}].Name.Equal["${itemName~}"]}
            total:Inc[${InvItems.Get[${i}].Quantity}]
    }
    return ${total}
}


; ==============================================================
; UI SERVICE -- runs refresh requests that need waits (functions only)
; ==============================================================
function ui_Service()
{
    AM_Config:AutoSave
    if ${AM_UI.PendingItems}
    {
        AM_UI.PendingItems:Set[FALSE]
        call ui_RefreshItems
    }
    if ${AM_UI.PendingBookmarks}
    {
        AM_UI.PendingBookmarks:Set[FALSE]
        call ui_RefreshBookmarks
    }
    if ${AM_UI.PendingStart}
    {
        AM_UI.PendingStart:Set[FALSE]
        call ui_DoStart
    }
    if ${AM_UI.PendingSuggest}
    {
        AM_UI.PendingSuggest:Set[FALSE]
        call helper_SuggestAmmoRange "${AM_Config.Ammo~}"
        call helper_UpdateDroneRange
    }
    if ${AM_UI.PendingSelect}
        call ui_ApplySelections
}

; Start request from the UI: runs in the script thread so ISXEVE calls are safe
function ui_DoStart()
{
    variable string err
    if ${AM_UI.Running}
        return
    AM_Ship:DetectSlots[TRUE]
    err:Set["${AM_Config.ValidationError~}"]
    if ${err.NotNULLOrEmpty}
    {
        AM_UI:Log["Cannot start: ${err~}"]
        return
    }
    AM_Config:Save
    AM_UI.StopRequested:Set[FALSE]
    AM_UI.Running:Set[TRUE]
    AM_UI:Log["Starting..."]
}

; No-wait selection attempt. TRUE = done (selected, nothing to select, or value not in a loaded list)
function:bool ui_TrySelect(string listName, string text)
{
    variable int i
    if !${text.NotNULLOrEmpty}
        return TRUE
    if !${LGUI2.Element[${listName}](exists)}
        return FALSE
    if ${LGUI2.Element[${listName}].ItemCount} <= 0
        return FALSE
    for (i:Set[1]; ${i} <= ${LGUI2.Element[${listName}].ItemCount}; i:Inc)
    {
        if ${LGUI2.Element[${listName}].Item[${i}].Data.Get[text].Equal["${text~}"]}
        {
            LGUI2.Element[${listName}]:SetItemSelected[${i},TRUE]
            return TRUE
        }
    }
    return TRUE
}

; Retries selections for combos whose lists were not available yet (e.g. on another tab).
; Called from ui_Service; gives up after ~600 attempts.
function ui_ApplySelections()
{
    variable bool allDone = TRUE
    variable string booster = "(none)"

    if ${AM_Config.BoosterName.NotNULLOrEmpty}
        booster:Set["${AM_Config.BoosterName~}"]

    call ui_TrySelect am_filament_list "${AM_Config.Filament~}"
    if !${Return}
        allDone:Set[FALSE]
    call ui_TrySelect am_bmabyss_list "${AM_Config.BMAbyss~}"
    if !${Return}
        allDone:Set[FALSE]
    call ui_TrySelect am_bmhome_list "${AM_Config.BMHome~}"
    if !${Return}
        allDone:Set[FALSE]
    call ui_TrySelect am_ammo_list "${AM_Config.Ammo~}"
    if !${Return}
        allDone:Set[FALSE]
    call ui_TrySelect am_drones_list "${AM_Config.Drones~}"
    if !${Return}
        allDone:Set[FALSE]
    call ui_TrySelect am_booster_list "${booster~}"
    if !${Return}
        allDone:Set[FALSE]

    AM_UI.SelectRetries:Inc
    if ${allDone} || ${AM_UI.SelectRetries} > 600
        AM_UI.PendingSelect:Set[FALSE]
}

; Select an entry in a combobox's popup listbox once its items have loaded
function ui_SelectByText(string listName, string text)
{
    variable int i
    variable int tries
    if !${text.NotNULLOrEmpty}
        return
    ; Items load asynchronously from itemsBinding: wait up to 1s, then leave it to ui_ApplySelections
    for (tries:Set[0]; ${tries} < 10; tries:Inc)
    {
        if ${LGUI2.Element[${listName}](exists)} && ${LGUI2.Element[${listName}].ItemCount} > 0
            break
        wait 1
    }
    if !${LGUI2.Element[${listName}](exists)}
        return
    for (i:Set[1]; ${i} <= ${LGUI2.Element[${listName}].ItemCount}; i:Inc)
    {
        if ${LGUI2.Element[${listName}].Item[${i}].Data.Get[text].Equal["${text~}"]}
        {
            LGUI2.Element[${listName}]:SetItemSelected[${i},TRUE]
            return
        }
    }
}

; Scan ship cargo + docked hangar once and fill filament/ammo/drone/booster lists
function ui_RefreshItems()
{
    variable int pass
    variable int i
    variable string child
    variable string itemName

    AM_UI.FilamentList:Clear
    AM_UI.AmmoList:Clear
    AM_UI.DroneList:Clear
    AM_UI.BoosterList:Clear
    AM_UI.FilamentList:Add["${AM_Config.Filament~}"]
    AM_UI.AmmoList:Add["${AM_Config.Ammo~}"]
    AM_UI.DroneList:Add["${AM_Config.Drones~}"]
    AM_UI.BoosterList:Add["(none)"]
    AM_UI.BoosterList:Add["${AM_Config.BoosterName~}"]

    for (pass:Set[1]; ${pass} <= 2; pass:Inc)
    {
        if ${pass} == 1
            child:Set["ShipCargo"]
        else
        {
            if !${Me.InStation}
                break
            call inv_HangarChild
            child:Set["${Return~}"]
            if !${child.NotNULLOrEmpty}
                break
        }

        call inv_LoadChild "${child~}"
        if !${Return}
            continue

        for (i:Set[1]; ${i} <= ${InvItems.Used} && ${i} <= 800; i:Inc)
        {
            itemName:Set["${InvItems.Get[${i}].Name~}"]
            if ${itemName.Find[Filament]}
                AM_UI.FilamentList:Add["${itemName~}"]
            elseif ${InvItems.Get[${i}].CategoryID} == 8
                AM_UI.AmmoList:Add["${itemName~}"]
            elseif ${InvItems.Get[${i}].CategoryID} == 18
                AM_UI.DroneList:Add["${itemName~}"]
            elseif ${InvItems.Get[${i}].Group.Find[Booster]}
                AM_UI.BoosterList:Add["${itemName~}"]
            if ${Math.Calc[${i}%50]} == 0
                wait 1
        }
    }

    AM_UI.FilamentList:Rebuild
    AM_UI.AmmoList:Rebuild
    AM_UI.DroneList:Rebuild
    AM_UI.BoosterList:Rebuild

    call ui_SelectByText am_filament_list "${AM_Config.Filament~}"
    call ui_SelectByText am_ammo_list "${AM_Config.Ammo~}"
    call ui_SelectByText am_drones_list "${AM_Config.Drones~}"
    if ${AM_Config.BoosterName.NotNULLOrEmpty}
        call ui_SelectByText am_booster_list "${AM_Config.BoosterName~}"
    else
        call ui_SelectByText am_booster_list "(none)"
    AM_UI.SelectRetries:Set[0]
    AM_UI.PendingSelect:Set[TRUE]
    AM_UI:Log["Item lists refreshed (filaments ${AM_UI.FilamentList.Names.Used}, ammo ${AM_UI.AmmoList.Names.Used}, drones ${AM_UI.DroneList.Names.Used}, boosters ${Math.Calc[${AM_UI.BoosterList.Names.Used}-1].Int})."]
}

function ui_RefreshBookmarks()
{
    variable index:bookmark bms
    variable int i

    AM_UI.BookmarkList:Clear
    AM_UI.BookmarkList:Add["${AM_Config.BMAbyss~}"]
    AM_UI.BookmarkList:Add["${AM_Config.BMHome~}"]
    EVE:GetBookmarks[bms]
    for (i:Set[1]; ${i} <= ${bms.Used}; i:Inc)
    {
        if ${bms.Get[${i}].JumpsTo} == 0
            AM_UI.BookmarkList:Add["${bms.Get[${i}].Label~}"]
    }
    AM_UI.BookmarkList:Rebuild
    call ui_SelectByText am_bmabyss_list "${AM_Config.BMAbyss~}"
    call ui_SelectByText am_bmhome_list "${AM_Config.BMHome~}"
    AM_UI.SelectRetries:Set[0]
    AM_UI.PendingSelect:Set[TRUE]
    AM_UI:Log["Bookmark list refreshed (${AM_UI.BookmarkList.Names.Used} in-system)."]
}

; Suggest an engage range from the fitted weapon (falls back to weapon family)
function helper_SuggestAmmoRange(string ammoName)
{
    variable int suggested = 30000
    variable int weaponRange = 0
    variable float modifier = 1.0

    if ${AM_Ship.ModuleUsable["${AM_Config.WeaponSlot~}"]} && ${MyShip.Module[${AM_Config.WeaponSlot}].OptimalRange} > 0
    {
        weaponRange:Set[${Math.Calc[${MyShip.Module[${AM_Config.WeaponSlot}].OptimalRange}+${MyShip.Module[${AM_Config.WeaponSlot}].AccuracyFalloff}].Int}]
        if ${weaponRange} > 0
            suggested:Set[${weaponRange}]
    }

    ; Missile launchers have no OptimalRange: use the loaded charge's
    ; MaxVelocity x MaxFlightTime (modulecharge members, ISXEVEChanges).
    ; This already reflects the loaded ammo, so skip the ammo-name modifier.
    if ${weaponRange} <= 0 && ${AM_Ship.ModuleUsable["${AM_Config.WeaponSlot~}"]} && ${MyShip.Module[${AM_Config.WeaponSlot}].Charge(exists)}
    {
        weaponRange:Set[${Math.Calc[${MyShip.Module[${AM_Config.WeaponSlot}].Charge.MaxVelocity}*${MyShip.Module[${AM_Config.WeaponSlot}].Charge.MaxFlightTime}].Int}]
        if ${weaponRange} > 0
        {
            AM_Config.AmmoRange:Set[${weaponRange}]
            AM_UI:Log["Suggested ammo engage range: ${weaponRange} m from loaded ${MyShip.Module[${AM_Config.WeaponSlot}].Charge.Type} (velocity x flight time)."]
            return
        }
    }

    if ${weaponRange} <= 0
    {
        if ${ammoName.Find["Heavy Assault Missile"]}
            suggested:Set[25000]
        elseif ${ammoName.Find["Heavy Missile"]}
            suggested:Set[70000]
        elseif ${ammoName.Find["Light Missile"]}
            suggested:Set[35000]
        elseif ${ammoName.Find["Cruise Missile"]}
            suggested:Set[180000]
        elseif ${ammoName.Find["Torpedo"]}
            suggested:Set[30000]
        elseif ${ammoName.Find["Rocket"]}
            suggested:Set[14000]
    }

    if ${ammoName.Find["Javelin"]}
        modifier:Set[1.25]
    elseif ${ammoName.Find["Precision"]}
        modifier:Set[1.12]
    elseif ${ammoName.Find["Fury"]} || ${ammoName.Find["Rage"]}
        modifier:Set[0.80]
    elseif ${ammoName.Find["Navy"]} || ${ammoName.Find["Republic Fleet"]} || ${ammoName.Find["Dread Guristas"]} || ${ammoName.Find["Dark Blood"]} || ${ammoName.Find["True Sansha"]}
        modifier:Set[1.05]

    suggested:Set[${Math.Calc[${suggested}*${modifier}].Int}]
    if ${suggested} > 250000
        suggested:Set[250000]
    if ${suggested} < 5000
        suggested:Set[5000]

    ; Only a rough table guess is available (e.g. docked: ISXEVE returns no module
    ; Charge in station). Never let a guess overwrite a range the user already set.
    if ${weaponRange} <= 0 && ${AM_Config.AmmoRange} > 0
    {
        AM_UI:Log["Suggest: launcher stats are not readable here (docked?). Keeping your ${AM_Config.AmmoRange} m. The real range is read and logged when you enter the abyss."]
        return
    }

    AM_Config.AmmoRange:Set[${suggested}]
    if ${weaponRange} <= 0
        AM_UI:Log["Suggested ammo engage range: ${suggested} m - ROUGH ESTIMATE (no weapon stats; load ammo in the launcher and press Suggest again)."]
    else
        AM_UI:Log["Suggested ammo engage range: ${suggested} m."]
}


; In space only: set the engage range to the loaded missile's real range
; (MaxVelocity x MaxFlightTime). ISXEVE reports these with skills and ship
; bonuses applied (verified in-game: 31640 m vs 32 km shown by the client).
; ISXEVE returns no module Charge in station, so this runs after undock and
; again on abyss entry. Turrets (OptimalRange > 0) are left alone.
function helper_UpdateMissileRange()
{
    variable int measured
    if !${AM_Ship.ModuleUsable["${AM_Config.WeaponSlot~}"]}
        return
    if ${MyShip.Module[${AM_Config.WeaponSlot}].OptimalRange} > 0
        return
    if !${MyShip.Module[${AM_Config.WeaponSlot}].Charge(exists)}
        return
    measured:Set[${Math.Calc[${MyShip.Module[${AM_Config.WeaponSlot}].Charge.MaxVelocity}*${MyShip.Module[${AM_Config.WeaponSlot}].Charge.MaxFlightTime}].Int}]
    if ${measured} < 5000 || ${measured} > 250000
        return
    if ${measured} == ${AM_Config.AmmoRange}
        return
    AM_UI:Log["Missile range from game: ${measured} m (${MyShip.Module[${AM_Config.WeaponSlot}].Charge.Type~}) - engage range updated from ${AM_Config.AmmoRange} m."]
    AM_Config.AmmoRange:Set[${measured}]
    AM_Config:Save
}


; Set DroneRange to the character's drone control distance (character
; attribute, ISXEVEChanges 'character' DroneControlDistance). Run in space.
; NOTE: verify in-game that this includes Drone Link Augmentor bonuses.
function helper_UpdateDroneRange()
{
    variable int measured
    if !${Me.DroneControlDistance(exists)}
        return
    measured:Set[${Me.DroneControlDistance.Int}]
    if ${measured} < 5000 || ${measured} > 300000
        return
    if ${measured} == ${AM_Config.DroneRange}
        return
    AM_UI:Log["Drone control range from game: ${measured} m - drone range updated from ${AM_Config.DroneRange} m."]
    AM_Config.DroneRange:Set[${measured}]
    AM_Config:Save
}


; ==============================================================
; BOOSTER TIMING (client-side; see header)
; ==============================================================

; Consume BoosterName from one inventory child.
; TRUE as soon as ConsumeBooster has been issued (the caller then records the
; dose time). The quantity re-count is only used for a log warning: a slow
; inventory refresh must never make the bot think it failed and dose again.
function:bool booster_ConsumeFrom(string childName)
{
    variable int idx
    variable int qtyBefore
    variable int qtyAfter

    if !${childName.NotNULLOrEmpty}
        return FALSE
    call inv_Find "${childName~}" "${AM_Config.BoosterName~}"
    idx:Set[${Return}]
    if ${idx} <= 0
        return FALSE
    qtyBefore:Set[${FoundItemQty}]

    AM_UI:Log["Consuming booster '${AM_Config.BoosterName~}' from ${childName~}..."]
    InvItems.Get[${idx}]:ConsumeBooster
    call helper_ConfirmModal 30
    wait 30

    call inv_Count "${childName~}" "${AM_Config.BoosterName~}"
    qtyAfter:Set[${Return}]
    if ${qtyAfter} >= ${qtyBefore}
        AM_UI:Log["NOTE: booster count did not drop yet (${qtyBefore} -> ${qtyAfter}); recording the dose anyway so it is not taken twice."]
    return TRUE
}

; If the booster timer has expired, dose. allowHangar = docked hangar may be used.
; NEVER stops the bot: failures only log a warning.
function booster_Check(bool allowHangar)
{
    variable bool consumed = FALSE
    variable string hangar

    if !${AM_Config.BoosterEnabled}
        return
    if ${AM_Config.BoosterSecondsLeft} > 0
        return

    call booster_ConsumeFrom "ShipCargo"
    consumed:Set[${Return}]

    if !${consumed} && ${allowHangar} && ${Me.InStation}
    {
        call inv_HangarChild
        hangar:Set["${Return~}"]
        ; Try consuming straight from the hangar first
        call booster_ConsumeFrom "${hangar~}"
        consumed:Set[${Return}]
        ; Fallback: move one unit to cargo and consume it there
        if !${consumed}
        {
            call inv_Find "${hangar~}" "${AM_Config.BoosterName~}"
            if ${Return} > 0
            {
                InvItems.Get[${Return}]:MoveTo[${MyShip.ID}, CargoHold, 1]
                wait 20
                call booster_ConsumeFrom "ShipCargo"
                consumed:Set[${Return}]
            }
        }
    }

    if ${consumed}
    {
        AM_Config.LastBoosterTime:Set[${Time.Timestamp}]
        AM_Config:Save
        AM_UI:Log["Booster consumed at ${Time.Time24} - saved. Next dose in ${AM_Config.BoosterMinutes} minutes."]
    }
    else
    {
        AM_UI:Log["WARNING: Booster '${AM_Config.BoosterName~}' is due but could not be found/consumed - continuing without it."]
    }
}

; Keep one spare booster in cargo so a dose can be taken at the filament spot
function booster_LoadSpare()
{
    variable string hangar
    if !${AM_Config.BoosterEnabled}
        return
    call inv_Count "ShipCargo" "${AM_Config.BoosterName~}"
    if ${Return} > 0
        return
    call inv_HangarChild
    hangar:Set["${Return~}"]
    call inv_Find "${hangar~}" "${AM_Config.BoosterName~}"
    if ${Return} > 0
    {
        InvItems.Get[${Return}]:MoveTo[${MyShip.ID}, CargoHold, 1]
        wait 15
        AM_UI:Log["Spare booster loaded into cargo."]
    }
}


; ==============================================================
; DOCK PREP
; ==============================================================
function prep_EmptyCargo()
{
    variable index:int64 ids
    variable int i

    AM_UI:Log["Emptying cargo hold..."]
    call inv_LoadChild "ShipCargo"
    for (i:Set[1]; ${i} <= ${InvItems.Used}; i:Inc)
    {
        ids:Insert[${InvItems.Get[${i}].ID}]
    }

    if ${ids.Used} > 0
    {
        EVE:MoveItemsTo[ids, MyStationHangar, Hangar]
        wait 20
        AM_UI:Log["Moved ${ids.Used} stack(s) to hangar."]
    }
    else
        AM_UI:Log["Cargo hold already empty."]

    EVE:StackItems[MyStationHangar, Hangar]
    wait 15
}

function prep_RepairShip()
{
    AM_UI:Log["Repairing ship..."]
    MyShip.ToItem:GetRepairQuote
    wait 50 ${EVEWindow[RepairShop](exists)}
    if !${EVEWindow[RepairShop](exists)}
    {
        AM_UI:Log["Repair window did not open (nothing to repair, or no repair facility)."]
        return
    }
    wait ${Math.Calc[10+${Math.Rand[15]}].Int}
    EVEWindow[RepairShop]:RepairAll
    call helper_ConfirmModal 30
    wait 10
    if ${EVEWindow[RepairShop](exists)}
        EVEWindow[RepairShop]:Close
    wait 10
    AM_UI:Log["Repair done."]
}

; Loads AmmoAmt from as many hangar stacks as needed. Never fatal.
function prep_GetAmmo()
{
    variable int i
    variable int need
    variable int take
    variable int moved = 0
    variable string hangar

    if !${AM_Config.Ammo.NotNULLOrEmpty} || ${AM_Config.AmmoAmt} <= 0
        return

    AM_UI:Log["Loading ammo: ${AM_Config.Ammo~} x${AM_Config.AmmoAmt}"]
    call inv_HangarChild
    hangar:Set["${Return~}"]
    call inv_LoadChild "${hangar~}"
    need:Set[${AM_Config.AmmoAmt}]
    for (i:Set[1]; ${i} <= ${InvItems.Used} && ${need} > 0; i:Inc)
    {
        if !${InvItems.Get[${i}].Name.Equal["${AM_Config.Ammo~}"]}
            continue
        take:Set[${InvItems.Get[${i}].Quantity}]
        if ${take} > ${need}
            take:Set[${need}]
        if ${take} <= 0
            continue
        InvItems.Get[${i}]:MoveTo[${MyShip.ID}, CargoHold, ${take}]
        wait 15
        need:Dec[${take}]
        moved:Inc[${take}]
    }

    if ${moved} == 0
        AM_UI:Log["WARNING: No '${AM_Config.Ammo~}' in hangar - running drones only."]
    elseif ${need} > 0
        AM_UI:Log["WARNING: Only ${moved} '${AM_Config.Ammo~}' available (wanted ${AM_Config.AmmoAmt})."]
    else
        AM_UI:Log["Ammo loaded OK."]
}

; Returns FALSE if no filament is available (fatal for the run loop)
function:bool prep_GetFilament()
{
    variable string hangar

    call inv_Count "ShipCargo" "${AM_Config.Filament~}"
    if ${Return} > 0
        return TRUE

    AM_UI:Log["Loading filament: ${AM_Config.Filament~}"]
    call inv_HangarChild
    hangar:Set["${Return~}"]
    call inv_Find "${hangar~}" "${AM_Config.Filament~}"
    if ${Return} <= 0
    {
        AM_UI:Log["ERROR: Filament '${AM_Config.Filament~}' not found in hangar!"]
        return FALSE
    }
    InvItems.Get[${Return}]:MoveTo[${MyShip.ID}, CargoHold, 1]
    wait 15
    call inv_Count "ShipCargo" "${AM_Config.Filament~}"
    if ${Return} <= 0
    {
        AM_UI:Log["ERROR: Filament move to cargo failed."]
        return FALSE
    }
    AM_UI:Log["Filament loaded OK."]
    return TRUE
}

; Returns FALSE only if the bay is empty and no drones can be sourced
function:bool prep_GetDrones()
{
    variable int idx
    variable float droneVol
    variable int missing
    variable string hangar

    AM_UI:Log["Checking drone bay..."]
    EVE:Execute[OpenDroneBayOfActiveShip]
    wait 20

    call inv_HangarChild
    hangar:Set["${Return~}"]
    call inv_Find "${hangar~}" "${AM_Config.Drones~}"
    idx:Set[${Return}]

    if ${idx} > 0
    {
        droneVol:Set[${InvItems.Get[${idx}].Volume}]
        if ${droneVol} <= 0
            droneVol:Set[10]
        missing:Set[${Math.Calc[(${MyShip.DronebayCapacity}-${MyShip.UsedDronebayCapacity})/${droneVol}].Int}]
        echo [AbyssalMonkey] Drone bay: ${MyShip.UsedDronebayCapacity}/${MyShip.DronebayCapacity} m3, drone ${droneVol} m3, missing ${missing}

        if ${missing} > 0
        {
            if ${missing} > ${FoundItemQty}
            {
                AM_UI:Log["WARNING: Only ${FoundItemQty} drones in hangar (need ${missing}). Loading all."]
                missing:Set[${FoundItemQty}]
            }
            InvItems.Get[${idx}]:MoveTo[${MyShip.ID}, DroneBay, ${missing}]
            wait 20
            EVE:StackItems[${MyShip.ID}, DroneBay]
            wait 10
            AM_UI:Log["Loaded ${missing}x ${AM_Config.Drones~}."]
        }
        else
            AM_UI:Log["Drone bay full."]
    }
    else
    {
        if ${MyShip.UsedDronebayCapacity} <= 0
        {
            AM_UI:Log["ERROR: Drone bay is empty and no '${AM_Config.Drones~}' in hangar!"]
            return FALSE
        }
        AM_UI:Log["No spare '${AM_Config.Drones~}' in hangar - continuing with what is in the bay."]
    }

    ; Close the drone bay window again (regression fix from 1.4.8)
    if ${EVEWindow[byCaption,"Drone Bay"](exists)}
        EVEWindow[byCaption,"Drone Bay"]:Close
    return TRUE
}

; Returns FALSE on a fatal prep error (bot stops, ship stays docked)
function:bool mod_DockPrep()
{
    AM_UI:Log["=== DOCK PREP START ==="]
    call inv_Open
    if !${Return}
    {
        AM_UI:Log["ERROR: Inventory window will not open."]
        return FALSE
    }

    call prep_EmptyCargo
    call prep_RepairShip
    call prep_GetAmmo
    call prep_GetFilament
    if !${Return}
        return FALSE
    call prep_GetDrones
    if !${Return}
        return FALSE
    call booster_Check TRUE
    call booster_LoadSpare

    AM_UI:Log["=== DOCK PREP COMPLETE ==="]
    return TRUE
}


; ==============================================================
; NAVIGATION
; ==============================================================

; Validates both bookmarks exist in-system
function:bool nav_ValidateBookmarks()
{
    call nav_FindBookmark "${AM_Config.BMAbyss~}"
    if ${Return} <= 0
    {
        AM_UI:Log["ERROR: Abyss bookmark '${AM_Config.BMAbyss~}' not found in this system!"]
        return FALSE
    }
    call nav_FindBookmark "${AM_Config.BMHome~}"
    if ${Return} <= 0
    {
        AM_UI:Log["ERROR: Home bookmark '${AM_Config.BMHome~}' not found in this system!"]
        return FALSE
    }
    return TRUE
}

; Returns the bookmark ID of an in-system bookmark with this label, or 0
function:int64 nav_FindBookmark(string label)
{
    variable index:bookmark bms
    variable int i
    EVE:GetBookmarks[bms]
    for (i:Set[1]; ${i} <= ${bms.Used}; i:Inc)
    {
        if ${bms.Get[${i}].Label.Equal["${label~}"]} && ${bms.Get[${i}].JumpsTo} == 0
            return ${bms.Get[${i}].ID}
    }
    return 0
}

function:bool nav_Undock()
{
    variable int attempt
    variable int startMs

    if !${Me.InStation}
        return TRUE

    AM_UI:Log["Undocking (checking local first)..."]
    call helper_WaitLocalSafe
    if !${Return}
        return FALSE

    for (attempt:Set[1]; ${attempt} <= 3; attempt:Inc)
    {
        EVE:Execute[CmdExitStation]
        startMs:Set[${LavishScript.RunningTime}]
        while ${Me.InStation} || !${Me.ToEntity(exists)}
        {
            call helper_ElapsedSec ${startMs}
            if ${Return} > 40
                break
            wait 10
        }
        if !${Me.InStation} && ${Me.ToEntity(exists)}
        {
            wait 40
            AM_UI:Log["Undocked."]
            call helper_UpdateMissileRange
            call helper_UpdateDroneRange
            return TRUE
        }
        AM_UI:Log["Undock attempt ${attempt} timed out - retrying."]
    }
    return FALSE
}

; Warp to an in-system bookmark and verify arrival (within 150 km)
function:bool nav_WarpToBookmark(string label)
{
    variable index:bookmark bms
    variable int i
    variable int bmIdx = 0
    variable int attempt
    variable int startMs

    EVE:GetBookmarks[bms]
    for (i:Set[1]; ${i} <= ${bms.Used}; i:Inc)
    {
        if ${bms.Get[${i}].Label.Equal["${label~}"]} && ${bms.Get[${i}].JumpsTo} == 0
        {
            bmIdx:Set[${i}]
            break
        }
    }
    if ${bmIdx} == 0
    {
        AM_UI:Log["ERROR: Bookmark '${label~}' not found."]
        return FALSE
    }
    if ${bms.Get[${bmIdx}].Distance} < 150000
        return TRUE

    for (attempt:Set[1]; ${attempt} <= 3; attempt:Inc)
    {
        AM_UI:Log["Warping to '${label~}' (attempt ${attempt})..."]
        bms.Get[${bmIdx}]:WarpTo[0]

        ; Wait for the warp to actually start (align can take 10s+)
        startMs:Set[${LavishScript.RunningTime}]
        while !${MyShip.ToEntity.Mode.Equal[3]}
        {
            call helper_ElapsedSec ${startMs}
            if ${Return} > 30
                break
            wait 5
        }
        if !${MyShip.ToEntity.Mode.Equal[3]}
        {
            if ${bms.Get[${bmIdx}].Distance} < 150000
                return TRUE
            continue
        }

        ; Wait for the warp to finish (max 3 min)
        startMs:Set[${LavishScript.RunningTime}]
        while ${MyShip.ToEntity.Mode.Equal[3]}
        {
            call helper_ElapsedSec ${startMs}
            if ${Return} > 180
                break
            wait 10
        }
        wait 30
        if ${bms.Get[${bmIdx}].Distance} < 150000
        {
            AM_UI:Log["Arrived at '${label~}'."]
            return TRUE
        }
    }
    AM_UI:Log["ERROR: Could not reach '${label~}'."]
    return FALSE
}

; Dock at the home bookmark's station/structure; verified, retried, time-limited
function:bool nav_DockHome()
{
    variable index:bookmark bms
    variable int i
    variable int bmIdx = 0
    variable int64 stationID
    variable int attempt
    variable int startMs

    if ${Me.InStation}
        return TRUE

    EVE:GetBookmarks[bms]
    for (i:Set[1]; ${i} <= ${bms.Used}; i:Inc)
    {
        if ${bms.Get[${i}].Label.Equal["${AM_Config.BMHome~}"]} && ${bms.Get[${i}].JumpsTo} == 0
        {
            bmIdx:Set[${i}]
            break
        }
    }
    if ${bmIdx} == 0
    {
        AM_UI:Log["ERROR: Home bookmark '${AM_Config.BMHome~}' not found."]
        return FALSE
    }
    stationID:Set[${bms.Get[${bmIdx}].ItemID}]

    AM_UI:Log["Returning home: '${AM_Config.BMHome~}'"]
    for (attempt:Set[1]; ${attempt} <= 4; attempt:Inc)
    {
        if ${stationID} > 0 && ${Entity[${stationID}](exists)}
            Entity[${stationID}]:Dock
        elseif ${bms.Get[${bmIdx}].ToEntity(exists)}
            bms.Get[${bmIdx}].ToEntity:Dock
        else
        {
            ; Station not resolvable from here: warp to the bookmark first
            call nav_WarpToBookmark "${AM_Config.BMHome~}"
            continue
        }

        startMs:Set[${LavishScript.RunningTime}]
        while !${Me.InStation}
        {
            call helper_ElapsedSec ${startMs}
            if ${Return} > 120
                break
            wait 10
        }
        if ${Me.InStation}
        {
            wait 30
            AM_UI:Log["Docked at home."]
            return TRUE
        }
        AM_UI:Log["Dock attempt ${attempt} did not complete - retrying."]
    }
    AM_UI:Log["ERROR: Could not dock at home."]
    return FALSE
}


; ==============================================================
; ENTITY HELPERS
; ==============================================================

; First entity on grid whose name equals entName, or 0
function:int64 ent_FindByName(string entName)
{
    variable index:entity ents
    variable int i
    EVE:QueryEntities[ents]
    for (i:Set[1]; ${i} <= ${ents.Used}; i:Inc)
    {
        if ${ents.Get[${i}].Name.Equal["${entName~}"]}
            return ${ents.Get[${i}].ID}
    }
    return 0
}

; First Transfer or Origin conduit on grid, or 0
function:int64 ent_FindConduit()
{
    variable index:entity ents
    variable int i
    EVE:QueryEntities[ents]
    for (i:Set[1]; ${i} <= ${ents.Used}; i:Inc)
    {
        if ${ents.Get[${i}].Name.Equal["Transfer Conduit (Triglavian)"]} || ${ents.Get[${i}].Name.Equal["Origin Conduit (Triglavian)"]}
            return ${ents.Get[${i}].ID}
    }
    return 0
}

; Number of hostiles on grid
function:int ent_CountHostiles()
{
    variable index:entity ents
    variable int i
    variable int n = 0
    EVE:QueryEntities[ents]
    for (i:Set[1]; ${i} <= ${ents.Used}; i:Inc)
    {
        if ${AM_Target.IsHostile[${ents.Get[${i}].ID}]}
            n:Inc
    }
    return ${n}
}

; TRUE if the current grid looks like an abyssal pocket
function:bool ent_IsInAbyss()
{
    variable index:entity ents
    variable int i
    if !${Me.ToEntity(exists)} || ${Me.InStation}
        return FALSE
    EVE:QueryEntities[ents]
    for (i:Set[1]; ${i} <= ${ents.Used}; i:Inc)
    {
        if ${ents.Get[${i}].Name.Equal["Triglavian Bioadaptive Cache"]} || ${ents.Get[${i}].Name.Equal["Triglavian Bioadaptive Cache Wreck"]}
            return TRUE
        if ${ents.Get[${i}].Name.Equal["Transfer Conduit (Triglavian)"]} || ${ents.Get[${i}].Name.Equal["Origin Conduit (Triglavian)"]}
            return TRUE
        if ${ents.Get[${i}].Group.Equal["Abyssal Spaceship Entities"]} || ${ents.Get[${i}].Group.Equal["Abyssal Drone Entities"]}
            return TRUE
    }
    return FALSE
}

; Approach an entity until within range; re-issues approach; time-limited
function:bool ent_ApproachUntil(int64 id, int range, int timeoutSec)
{
    variable int startMs = ${LavishScript.RunningTime}
    variable int lastIssue = 0

    while ${Entity[${id}](exists)} && ${Entity[${id}].Distance} > ${range}
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > ${timeoutSec}
            return FALSE
        if ${Math.Calc[${LavishScript.RunningTime}-${lastIssue}]} > 15000
        {
            Entity[${id}]:Approach
            lastIssue:Set[${LavishScript.RunningTime}]
        }
        wait 10
    }
    return ${Entity[${id}](exists)}
}


; ==============================================================
; DRONES
; ==============================================================
variable(script) int DroneLastLaunchMs = 0
variable(script) int DroneLastEngageMs = 0

function drones_Recall()
{
    variable index:int64 ids
    variable int startMs = ${LavishScript.RunningTime}
    variable int lastIssue = 0

    Me:GetActiveDroneIDs[ids]
    if ${ids.Used} == 0
        return
    AM_UI:Log["Recalling drones..."]
    while ${ids.Used} > 0
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 60
        {
            AM_UI:Log["WARNING: ${ids.Used} drone(s) did not return within 60s - continuing without them."]
            return
        }
        if ${Math.Calc[${LavishScript.RunningTime}-${lastIssue}]} > 10000
        {
            EVE:DronesReturnToDroneBay[ids]
            lastIssue:Set[${LavishScript.RunningTime}]
        }
        wait 10
        Me:GetActiveDroneIDs[ids]
    }
    AM_UI:Log["All drones recovered."]
}

; Launch missing drones and point idle / misdirected drones at the active target
function drones_Manage()
{
    variable index:activedrone drones
    variable index:int64 ids
    variable int i
    variable bool needEngage = FALSE

    Me:GetActiveDroneIDs[ids]
    if ${ids.Used} < ${Me.MaxActiveDrones} && ${MyShip.UsedDronebayCapacity} > 0
    {
        if ${Math.Calc[${LavishScript.RunningTime}-${DroneLastLaunchMs}]} > 30000
        {
            MyShip:LaunchAllDrones
            DroneLastLaunchMs:Set[${LavishScript.RunningTime}]
            AM_UI:Log["Launching drones (${ids.Used}/${Me.MaxActiveDrones} out)."]
            return
        }
    }

    if !${Me.ActiveTarget(exists)} || ${ids.Used} == 0
        return
    if ${AM_Target.IsDroneAvoid["${Me.ActiveTarget.Name~}"]}
        return
    ; Drones ignore orders beyond control range - wait until the target is in reach
    if ${Me.ActiveTarget.Distance} > ${AM_Config.DroneRange}
        return

    Me:GetActiveDrones[drones]
    for (i:Set[1]; ${i} <= ${drones.Used}; i:Inc)
    {
        if ${drones.Get[${i}].State} == 0
            needEngage:Set[TRUE]
        if ${drones.Get[${i}].Target(exists)} && ${AM_Target.IsDroneAvoid["${drones.Get[${i}].Target.Name~}"]}
            needEngage:Set[TRUE]
    }

    if ${needEngage} && ${Math.Calc[${LavishScript.RunningTime}-${DroneLastEngageMs}]} > 5000
    {
        EVE:DronesEngageMyTarget[ids]
        DroneLastEngageMs:Set[${LavishScript.RunningTime}]
    }
}


; ==============================================================
; COMBAT
; ==============================================================

; Lock hostiles (priority first), pick an active target, fire the weapon
function combat_Tick()
{
    variable index:entity ents
    variable index:entity locked
    variable int i
    variable int pass
    variable int maxLocks
    variable int lockCount
    variable float lockRange
    variable int64 best = 0
    variable int bestTier = 99
    variable float bestDist = 0
    variable int tier
    variable float missileRange = 0

    ; --- LOCKS ---
    maxLocks:Set[${Me.MaxLockedTargets}]
    if ${MyShip.MaxLockedTargets} < ${maxLocks}
        maxLocks:Set[${MyShip.MaxLockedTargets}]
    if ${maxLocks} < 1
        maxLocks:Set[1]
    lockCount:Set[${Math.Calc[${Me.TargetCount}+${Me.TargetingCount}].Int}]

    lockRange:Set[${AM_Config.DroneRange}]
    if ${AM_Config.AmmoRange} > ${lockRange}
        lockRange:Set[${AM_Config.AmmoRange}]
    if ${MyShip.MaxTargetRange} > 0 && ${MyShip.MaxTargetRange} < ${lockRange}
        lockRange:Set[${MyShip.MaxTargetRange}]

    if ${lockCount} < ${maxLocks}
    {
        EVE:QueryEntities[ents]
        ; pass 1 = priority targets, pass 2 = everything else
        for (pass:Set[1]; ${pass} <= 2 && ${lockCount} < ${maxLocks}; pass:Inc)
        {
            for (i:Set[1]; ${i} <= ${ents.Used} && ${lockCount} < ${maxLocks}; i:Inc)
            {
                if ${ents.Get[${i}].IsLockedTarget} || ${ents.Get[${i}].BeingTargeted}
                    continue
                if ${ents.Get[${i}].Distance} > ${lockRange}
                    continue
                if !${AM_Target.IsHostile[${ents.Get[${i}].ID}]}
                    continue
                if ${pass} == 1 && !${AM_Target.IsPriority["${ents.Get[${i}].Name~}"]}
                    continue
                echo [AbyssalMonkey] Locking: ${ents.Get[${i}].Name~}
                ents.Get[${i}]:LockTarget
                lockCount:Inc
            }
        }
    }

    ; --- ACTIVE TARGET (by reach: see obj_Targeting.Tier; nearest within a tier) ---
    if ${AM_Ship.ModuleUsable["${AM_Config.WeaponSlot~}"]}
        missileRange:Set[${AM_Config.AmmoRange}]
    Me:GetTargets[locked]
    for (i:Set[1]; ${i} <= ${locked.Used}; i:Inc)
    {
        if !${AM_Target.IsHostile[${locked.Get[${i}].ID}]}
            continue
        tier:Set[${AM_Target.Tier[${locked.Get[${i}].ID},${missileRange}]}]
        if ${tier} < ${bestTier} || (${tier} == ${bestTier} && ${locked.Get[${i}].Distance} < ${bestDist})
        {
            best:Set[${locked.Get[${i}].ID}]
            bestTier:Set[${tier}]
            bestDist:Set[${locked.Get[${i}].Distance}]
        }
    }
    ; Keep the current active target if it is as good as the best (avoids flip-flopping)
    if ${best} != 0 && ${Me.ActiveTarget(exists)} && ${Me.ActiveTarget.IsLockedTarget} && ${AM_Target.IsHostile[${Me.ActiveTarget.ID}]}
    {
        if ${AM_Target.Tier[${Me.ActiveTarget.ID},${missileRange}]} <= ${bestTier}
            best:Set[${Me.ActiveTarget.ID}]
    }

    if ${best} != 0 && ${Entity[${best}](exists)}
    {
        if !${Entity[${best}].IsActiveTarget}
            Entity[${best}]:MakeActiveTarget

        ; --- WEAPON ---
        if ${AM_Ship.ModuleUsable["${AM_Config.WeaponSlot~}"]} && !${MyShip.Module[${AM_Config.WeaponSlot}].IsActive} && !${MyShip.Module[${AM_Config.WeaponSlot}].IsReloading}
        {
            if ${Me.ActiveTarget(exists)} && ${Me.ActiveTarget.Distance} <= ${AM_Config.AmmoRange}
                MyShip.Module[${AM_Config.WeaponSlot}]:Activate
        }
    }

    ; --- DRONES ---
    call drones_Manage
}

; HP watchdog: no new runs after a low-HP event (cannot leave an abyss early)
function combat_HPCheck()
{
    if !${AM_Ship.HPLow}
        return
    if ${LowHPWarned}
        return
    LowHPWarned:Set[TRUE]
    AM_UI.StopRequested:Set[TRUE]
    AM_UI:Log["WARNING: LOW HP (shield ${MyShip.ShieldPct.Int}% / armor ${MyShip.ArmorPct.Int}%). Finishing this abyss, then docking and stopping."]
}


; ==============================================================
; ABYSS -- CONFIRM FILAMENT WINDOW
; The window exists before its buttons are built, so poll for the button.
; Returns TRUE once the window closed or the trace appeared.
; ==============================================================

; Returns the index of the button whose text or name is "Activate", else 0
function:int abyss_FindActivateButton(string caption)
{
    variable int i
    variable int count
    count:Set[${EVEWindow[ByCaption,"${caption~}"].NumButtons}]
    for (i:Set[1]; ${i} <= ${count}; i:Inc)
    {
        if ${EVEWindow[ByCaption,"${caption~}"].Button[${i}].Text.Find[Activate]}
            return ${i}
        if ${EVEWindow[ByCaption,"${caption~}"].Button[${i}].Name.Find[Activate]}
            return ${i}
    }
    return 0
}

function:bool abyss_ConfirmFilament()
{
    variable string caption = "${AM_Config.Filament~}"
    variable int startMs = ${LavishScript.RunningTime}
    variable int presses = 0
    variable int btn
    variable int i
    variable bool pressed

    wait 50 ${EVEWindow[ByCaption,"${caption~}"](exists)}
    if !${EVEWindow[ByCaption,"${caption~}"](exists)}
    {
        AM_UI:Log["Filament window '${caption~}' did not open."]
        call helper_ConfirmModal 10
        return ${Return}
    }

    ; Up to 20s, max 3 presses
    while ${Math.Calc[${LavishScript.RunningTime}-${startMs}]} < 20000 && ${presses} < 3
    {
        pressed:Set[FALSE]
        call abyss_FindActivateButton "${caption~}"
        btn:Set[${Return}]
        if ${btn} > 0
        {
            EVEWindow[ByCaption,"${caption~}"].Button[${btn}]:Press
            pressed:Set[TRUE]
        }
        elseif ${EVEWindow[ByCaption,"${caption~}"].Button[Activate](exists)}
        {
            EVEWindow[ByCaption,"${caption~}"].Button[Activate]:Press
            pressed:Set[TRUE]
        }
        elseif ${EVEWindow[ByCaption,"${caption~}"].Button[button](exists)}
        {
            EVEWindow[ByCaption,"${caption~}"].Button[button]:Press
            pressed:Set[TRUE]
        }

        if ${pressed}
        {
            presses:Inc
            AM_UI:Log["Pressed Activate (attempt ${presses})."]
            call helper_ConfirmModal 10
            wait 50 !${EVEWindow[ByCaption,"${caption~}"](exists)}
        }
        else
            wait 5

        if !${EVEWindow[ByCaption,"${caption~}"](exists)}
            return TRUE
        call ent_FindByName "Abyssal Trace"
        if ${Return} != 0
            return TRUE
    }

    ; Failed: log what ISXEVE sees in the window
    AM_UI:Log["Filament window has ${EVEWindow[ByCaption,"${caption~}"].NumButtons} button(s), ${presses} press(es) sent:"]
    for (i:Set[1]; ${i} <= ${EVEWindow[ByCaption,"${caption~}"].NumButtons}; i:Inc)
        AM_UI:Log["  button ${i}: name='${EVEWindow[ByCaption,"${caption~}"].Button[${i}].Name~}' text='${EVEWindow[ByCaption,"${caption~}"].Button[${i}].Text~}'"]
    return FALSE
}


; ==============================================================
; ABYSS -- ENTER (filament + trace)
; Returns 0 = in abyss, 1 = aborted safely (go home, keep running), 2 = fault
; ==============================================================
function:int abyss_Enter()
{
    variable int idx
    variable int64 traceID = 0
    variable int startMs
    variable int lastActivate = 0
    variable bool usedKeyboard = FALSE

    ; Safety checks at the filament spot
    call helper_IsLocalSafe
    if !${Return}
    {
        AM_UI:Log["Hostile in local at the filament spot - aborting this run."]
        return 1
    }
    if ${AM_Ship.HPLow}
    {
        AM_UI:Log["HP below thresholds - not activating a filament."]
        AM_UI.StopRequested:Set[TRUE]
        return 1
    }

    call booster_Check FALSE

    AM_UI:Log["Activating filament: ${AM_Config.Filament~}"]
    call inv_Find "ShipCargo" "${AM_Config.Filament~}"
    idx:Set[${Return}]
    if ${idx} <= 0
    {
        AM_UI:Log["ERROR: Filament not found in cargo!"]
        return 2
    }
    InvItems.Get[${idx}]:UseAbyssalFilament

    ; Press Activate in the filament window
    call abyss_ConfirmFilament
    if !${Return}
        AM_UI:Log["WARNING: Filament activation not confirmed - waiting for trace anyway."]

    ; Wait up to 60s for the Abyssal Trace
    AM_UI:Log["Waiting for Abyssal Trace..."]
    startMs:Set[${LavishScript.RunningTime}]
    while ${traceID} == 0
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 60
            break
        call ent_FindByName "Abyssal Trace"
        traceID:Set[${Return}]
        if ${traceID} == 0
            wait 10
    }
    if ${traceID} == 0
    {
        AM_UI:Log["ERROR: Abyssal Trace did not appear after 60s."]
        return 2
    }

    AM_UI:Log["Abyssal Trace found - approaching..."]
    call ent_ApproachUntil ${traceID} 2500 90
    if !${Return}
    {
        AM_UI:Log["ERROR: Could not get within 2500m of the trace."]
        return 2
    }

    ; Activate, confirm, and verify we actually entered (max 60s)
    AM_UI:Log["Jumping into abyss..."]
    startMs:Set[${LavishScript.RunningTime}]
    while TRUE
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 60
            break
        if ${Entity[${traceID}](exists)} && ${Math.Calc[${LavishScript.RunningTime}-${lastActivate}]} > 15000
        {
            Entity[${traceID}]:Activate
            lastActivate:Set[${LavishScript.RunningTime}]
            call helper_ConfirmModal 30
            if !${Return} && !${usedKeyboard}
            {
                ; Legacy fallback (v1.x behaviour) if no modal was detected
                wait 30
                if ${Entity[${traceID}](exists)}
                {
                    Keyboard:Press[enter]
                    usedKeyboard:Set[TRUE]
                }
            }
        }
        wait 20
        if !${Entity[${traceID}](exists)}
        {
            call ent_IsInAbyss
            if ${Return}
            {
                AM_UI:Log["Inside abyssal space."]
                return 0
            }
        }
    }
    AM_UI:Log["ERROR: Abyss entry could not be verified."]
    return 2
}


; ==============================================================
; ABYSS -- ONE ROOM
; Returns 0 = moved to next room, 1 = exited via Origin Conduit, 2 = fault
; ==============================================================
function:int abyss_Room(int roomNumber)
{
    variable int startMs
    variable int lastOrbit = 0
    variable int clearChecks = 0
    variable int64 cacheID = 0
    variable int64 wreckID = 0
    variable int64 gateID = 0
    variable bool isOrigin = FALSE
    variable bool skipLoot = FALSE
    variable int roomStartMs = ${LavishScript.RunningTime}
    variable int lastActivate = 0
    variable bool usedKeyboard = FALSE
    variable index:int64 cacheDrones

    AM_UI:Log["--- Room ${roomNumber} (abyss time ${Math.Calc[(${LavishScript.RunningTime}-${AM_UI.AbyssStartMs})/1000].Int}s) ---"]
    if ${AM_Config.Disable3D}
        AM_Ship:Set3D[FALSE]

    ; 1. Wait (max 45s) for hostiles to appear
    startMs:Set[${LavishScript.RunningTime}]
    call ent_CountHostiles
    while ${Return} == 0
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 45
        {
            AM_UI:Log["No hostiles appeared after 45s - treating room as clear."]
            break
        }
        wait 10
        call ent_CountHostiles
    }

    ; 2. Drones + defensive modules
    MyShip:LaunchAllDrones
    DroneLastLaunchMs:Set[${LavishScript.RunningTime}]
    AM_Ship:DefensiveOn

    call ent_FindByName "Triglavian Bioadaptive Cache"
    cacheID:Set[${Return}]

    ; 3. Combat loop: until no hostiles on two consecutive checks (max 12 min)
    startMs:Set[${LavishScript.RunningTime}]
    while ${clearChecks} < 2
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 720
        {
            AM_UI:Log["WARNING: Combat timeout (12 min) - moving on to the gate."]
            break
        }

        ; Keep station on the cache (orbit, or approach if distance = 0); re-issue every 45s
        if ${cacheID} != 0 && ${Entity[${cacheID}](exists)} && ${Math.Calc[${LavishScript.RunningTime}-${lastOrbit}]} > 45000
        {
            if ${AM_Config.CacheOrbitDistance} > 0
                Entity[${cacheID}]:Orbit[${AM_Config.CacheOrbitDistance}]
            else
                Entity[${cacheID}]:Approach
            lastOrbit:Set[${LavishScript.RunningTime}]
        }

        AM_Ship:DefensiveOn
        call combat_HPCheck
        call combat_Tick

        call ent_CountHostiles
        if ${Return} == 0
            clearChecks:Inc
        else
            clearChecks:Set[0]
        wait 10
    }
    AM_UI:Log["Room ${roomNumber}: hostiles cleared."]

    ; Abyss timer: skip loot when time is short
    call helper_ElapsedSec ${AM_UI.AbyssStartMs}
    if ${Return} > ${Math.Calc[${AM_Config.SkipLootAfterMin}*60].Int}
    {
        skipLoot:Set[TRUE]
        AM_UI:Log["Abyss time > ${AM_Config.SkipLootAfterMin} min - skipping cache/loot, heading for the gate."]
    }

    ; 4. Kill the cache (max 3 min)
    if !${skipLoot} && ${cacheID} != 0 && ${Entity[${cacheID}](exists)}
    {
        AM_UI:Log["Attacking Triglavian Bioadaptive Cache."]
        startMs:Set[${LavishScript.RunningTime}]
        while ${Entity[${cacheID}](exists)}
        {
            call helper_ElapsedSec ${startMs}
            if ${Return} > 180
            {
                AM_UI:Log["WARNING: Cache not destroyed after 3 min - skipping."]
                break
            }
            if !${Entity[${cacheID}].IsLockedTarget} && !${Entity[${cacheID}].BeingTargeted}
            {
                if ${Entity[${cacheID}].Distance} > ${MyShip.MaxTargetRange}
                    Entity[${cacheID}]:Approach
                else
                    Entity[${cacheID}]:LockTarget
            }
            elseif ${Entity[${cacheID}].IsLockedTarget} && !${Entity[${cacheID}].IsActiveTarget}
                Entity[${cacheID}]:MakeActiveTarget

            if ${Entity[${cacheID}].IsActiveTarget}
            {
                if ${AM_Ship.ModuleUsable["${AM_Config.WeaponSlot~}"]} && !${MyShip.Module[${AM_Config.WeaponSlot}].IsActive} && ${Entity[${cacheID}].Distance} <= ${AM_Config.AmmoRange}
                    MyShip.Module[${AM_Config.WeaponSlot}]:Activate
                call drones_Manage
                if ${Math.Calc[${LavishScript.RunningTime}-${DroneLastEngageMs}]} > 15000
                {
                    Me:GetActiveDroneIDs[cacheDrones]
                    if ${cacheDrones.Used} > 0
                        EVE:DronesEngageMyTarget[cacheDrones]
                    DroneLastEngageMs:Set[${LavishScript.RunningTime}]
                }
            }
            AM_Ship:DefensiveOn
            call combat_HPCheck
            wait 10
        }
        if !${Entity[${cacheID}](exists)}
            AM_UI:Log["Cache destroyed."]
    }

    ; 5. Loot the cache wreck (max 90s approach)
    if !${skipLoot}
    {
        startMs:Set[${LavishScript.RunningTime}]
        while ${wreckID} == 0
        {
            call helper_ElapsedSec ${startMs}
            if ${Return} > 10
                break
            call ent_FindByName "Triglavian Bioadaptive Cache Wreck"
            wreckID:Set[${Return}]
            if ${wreckID} == 0
                wait 10
        }
        if ${wreckID} != 0
        {
            AM_UI:Log["Approaching cache wreck..."]
            call ent_ApproachUntil ${wreckID} 2000 90
            if ${Return}
            {
                call abyss_LootWreck ${wreckID}
            }
            else
                AM_UI:Log["WARNING: Could not reach the wreck in time - skipping loot."]
        }
        else
            AM_UI:Log["No cache wreck found."]
    }

    ; 6. Recall drones and reload before the gate
    call drones_Recall
    EVE:Execute[CmdReloadAmmo]

    ; 7. Find the conduit (retry 60s)
    startMs:Set[${LavishScript.RunningTime}]
    while ${gateID} == 0
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 60
            break
        call ent_FindConduit
        gateID:Set[${Return}]
        if ${gateID} == 0
            wait 10
    }
    if ${gateID} == 0
    {
        AM_UI:Log["ERROR: No conduit found in room ${roomNumber}!"]
        return 2
    }
    if ${Entity[${gateID}].Name.Equal["Origin Conduit (Triglavian)"]}
        isOrigin:Set[TRUE]

    AM_UI:Log["Gate: ${Entity[${gateID}].Name~} - approaching."]
    call ent_ApproachUntil ${gateID} 2500 150
    if !${Return}
    {
        AM_UI:Log["ERROR: Could not reach the conduit."]
        return 2
    }

    ; 8. Activate and verify the transition (gate disappears from our grid), max 60s
    startMs:Set[${LavishScript.RunningTime}]
    while ${Entity[${gateID}](exists)}
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 60
        {
            AM_UI:Log["ERROR: Conduit activation did not move us."]
            return 2
        }
        if ${Math.Calc[${LavishScript.RunningTime}-${lastActivate}]} > 10000
        {
            if ${Entity[${gateID}].Distance} > 2500
                Entity[${gateID}]:Approach
            Entity[${gateID}]:Activate
            lastActivate:Set[${LavishScript.RunningTime}]
            call helper_ConfirmModal 20
            if !${Return} && !${usedKeyboard}
            {
                wait 30
                if ${Entity[${gateID}](exists)}
                {
                    Keyboard:Press[enter]
                    usedKeyboard:Set[TRUE]
                }
            }
        }
        wait 10
    }

    AM_UI.RoomsCleared:Inc
    call helper_ElapsedSec ${roomStartMs}
    AM_UI:Log["Room ${roomNumber} done in ${Return}s."]

    ; Let the new grid load (max 30s)
    startMs:Set[${LavishScript.RunningTime}]
    while !${Me.ToEntity(exists)}
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 30
            break
        wait 10
    }
    wait 50

    if ${isOrigin}
        return 1
    return 0
}

; Open the cache wreck (entity:Open) and move everything to cargo
function abyss_LootWreck(int64 wreckID)
{
    variable index:eveinvchildwindow children
    variable index:item loot
    variable index:int64 lootIDs
    variable int i
    variable bool gotItems = FALSE

    Entity[${wreckID}]:Open
    wait 50 ${EVEWindow[Inventory].ChildWindow[${wreckID}](exists)}

    if ${EVEWindow[Inventory].ChildWindow[${wreckID}](exists)}
    {
        EVEWindow[Inventory].ChildWindow[${wreckID}]:GetItems[loot]
        gotItems:Set[TRUE]
    }
    else
    {
        ; Fallback (1.4.8 behaviour): look for the "ItemWreck" child
        EVEWindow[Inventory]:GetChildren[children]
        for (i:Set[1]; ${i} <= ${children.Used}; i:Inc)
        {
            if ${children.Get[${i}].Name.Equal["ItemWreck"]}
            {
                children.Get[${i}]:GetItems[loot]
                gotItems:Set[TRUE]
                break
            }
        }
    }

    if !${gotItems}
    {
        AM_UI:Log["WARNING: Wreck window did not open - no loot."]
        return
    }

    for (i:Set[1]; ${i} <= ${loot.Used}; i:Inc)
    {
        lootIDs:Insert[${loot.Get[${i}].ID}]
    }

    if ${lootIDs.Used} > 0
    {
        EVE:MoveItemsTo[lootIDs, ${MyShip.ID}, CargoHold]
        wait 20
        if ${EVEWindow[Inventory].ChildWindow[ShipCargo](exists)}
            EVEWindow[Inventory].ChildWindow[ShipCargo]:StackAll
        AM_UI:Log["Looted ${lootIDs.Used} stack(s) from the cache wreck."]
    }
    else
        AM_UI:Log["Cache wreck was empty."]
}


; ==============================================================
; ABYSS -- RUN ALL ROOMS
; Returns TRUE once back in normal space, FALSE if we could not get out.
; ==============================================================
function:bool abyss_Run()
{
    variable int room = 0
    variable int result

    AM_UI:Log["=== ABYSS RUN START ==="]
    AM_UI.InAbyss:Set[TRUE]
    if ${AM_UI.AbyssStartMs} == 0
        AM_UI.AbyssStartMs:Set[${LavishScript.RunningTime}]
    LowHPWarned:Set[FALSE]
    call helper_UpdateMissileRange
    call helper_UpdateDroneRange

    ; Normal tiers have 3 pockets; cap at 6 for safety
    while ${room} < 6
    {
        room:Inc
        call abyss_Room ${room}
        result:Set[${Return}]

        if ${result} == 1
            break
        if ${result} == 2
        {
            ; Something failed: keep trying the gate until the abyss timer runs out
            AM_UI.StopRequested:Set[TRUE]
            AM_UI.Faults:Inc
            call helper_ElapsedSec ${AM_UI.AbyssStartMs}
            if ${Return} > 1260
            {
                AM_UI:Log["ERROR: Abyss time exhausted - giving up."]
                break
            }
            call ent_IsInAbyss
            if !${Return}
                break
            AM_UI:Log["Retrying this room's gate..."]
            room:Dec
            wait 20
        }
    }

    AM_UI.InAbyss:Set[FALSE]
    AM_UI.AbyssStartMs:Set[0]
    if ${AM_Config.Disable3D}
        AM_Ship:Set3D[TRUE]
    AM_Ship:DefensiveOff

    call ent_IsInAbyss
    if ${Return}
        return FALSE
    AM_UI:Log["=== ABYSS RUN COMPLETE - back in normal space ==="]
    return TRUE
}


; ==============================================================
; MAIN
; ==============================================================
function main()
{
    variable int startMs
    variable bool ok
    variable int faultTries = 0

    echo [AbyssalMonkey] Starting v2.1...

    ; Wait (max 5 min) for ISXEVE
    startMs:Set[${LavishScript.RunningTime}]
    while !${ISXEVE.IsReady}
    {
        call helper_ElapsedSec ${startMs}
        if ${Return} > 300
        {
            echo [AbyssalMonkey] ISXEVE not ready after 5 minutes - exiting.
            return
        }
        wait 10
    }

    AM_Config:Load
    AM_UI:Load
    EVE:RefreshBookmarks
    AM_Ship:DetectSlots[TRUE]
    AM_UI:Log["AbyssalMonkey v2.1 - Ready. Configure settings and press Start."]

    while !${AM_UI.Quit}
    {
        ; ---------------- IDLE ----------------
        AM_UI.State:Set["IDLE"]
        while !${AM_UI.Running} && !${AM_UI.Quit}
        {
            call ui_Service
            wait 5
        }
        if ${AM_UI.Quit}
            break

        if ${AM_Config.AmmoRange} <= 0
            call helper_SuggestAmmoRange "${AM_Config.Ammo~}"

        AM_UI:Log["Run loop started."]
        faultTries:Set[0]

        ; ---------------- STARTUP STATE ----------------
        if ${Me.InStation}
        {
            AM_UI:Log["Startup: docked."]
            AM_UI.State:Set["DOCKED"]
        }
        else
        {
            call ent_IsInAbyss
            if ${Return}
            {
                AM_UI:Log["Startup: in abyssal space - continuing the run."]
                RunEnteredAbyss:Set[TRUE]
                RunStartMs:Set[${LavishScript.RunningTime}]
                AM_UI.State:Set["ABYSS"]
            }
            else
            {
                AM_UI:Log["Startup: in normal space - docking first."]
                AM_UI.State:Set["RETURN"]
            }
        }
        call booster_Check ${Me.InStation}

        ; ---------------- STATE MACHINE ----------------
        while ${AM_UI.Running}
        {
            call ui_Service

            switch ${AM_UI.State}
            {
                case DOCKED
                    if ${AM_UI.StopRequested}
                    {
                        AM_UI:Log["Stopped (docked)."]
                        AM_UI.Running:Set[FALSE]
                        break
                    }
                    if ${AM_Config.MaxRuns} > 0 && ${AM_UI.RunsCompleted} >= ${AM_Config.MaxRuns}
                    {
                        AM_UI:Log["MaxRuns (${AM_Config.MaxRuns}) reached - stopping."]
                        AM_UI.Running:Set[FALSE]
                        break
                    }
                    call nav_ValidateBookmarks
                    if !${Return}
                    {
                        AM_UI.Running:Set[FALSE]
                        break
                    }
                    call mod_DockPrep
                    if !${Return}
                    {
                        AM_UI:Log["Dock prep failed - stopping (ship is safe in station)."]
                        AM_UI.Running:Set[FALSE]
                        break
                    }
                    RunEnteredAbyss:Set[FALSE]
                    RunStartMs:Set[${LavishScript.RunningTime}]
                    AM_UI.State:Set["UNDOCK"]
                    break

                case UNDOCK
                    call nav_Undock
                    if ${Return}
                        AM_UI.State:Set["WARP"]
                    elseif ${Me.InStation}
                    {
                        AM_UI:Log["Undock cancelled/failed - stopping (docked)."]
                        AM_UI.Running:Set[FALSE]
                    }
                    else
                        AM_UI.State:Set["FAULT"]
                    break

                case WARP
                    call nav_WarpToBookmark "${AM_Config.BMAbyss~}"
                    if ${Return}
                        AM_UI.State:Set["ACTIVATE"]
                    else
                        AM_UI.State:Set["FAULT"]
                    break

                case ACTIVATE
                    call abyss_Enter
                    if ${Return} == 0
                    {
                        RunEnteredAbyss:Set[TRUE]
                        AM_UI.State:Set["ABYSS"]
                    }
                    elseif ${Return} == 1
                        AM_UI.State:Set["RETURN"]
                    else
                        AM_UI.State:Set["FAULT"]
                    break

                case ABYSS
                    call abyss_Run
                    if ${Return}
                        AM_UI.State:Set["RETURN"]
                    else
                        AM_UI.State:Set["FAULT"]
                    break

                case RETURN
                    call nav_DockHome
                    if ${Return}
                    {
                        if ${RunEnteredAbyss}
                        {
                            RunEnteredAbyss:Set[FALSE]
                            AM_UI.RunsCompleted:Inc
                            call helper_ElapsedSec ${RunStartMs}
                            AM_UI.LastRunSec:Set[${Return}]
                            AM_UI.TotalRunSec:Inc[${Return}]
                            AM_UI:Log["=== RUN ${AM_UI.RunsCompleted} COMPLETE (${AM_UI.LastRunSec}s) ==="]
                        }
                        AM_UI.State:Set["DOCKED"]
                    }
                    else
                        AM_UI.State:Set["FAULT"]
                    break

                case FAULT
                    ; Safety path: never leave the ship idle in space
                    AM_UI.Faults:Inc
                    AM_UI.StopRequested:Set[TRUE]
                    faultTries:Inc
                    AM_UI:Log["FAULT (${faultTries}) - trying to get the ship safe."]
                    if ${Me.InStation}
                    {
                        AM_UI:Log["Ship is docked - stopping."]
                        AM_UI.Running:Set[FALSE]
                        break
                    }
                    call ent_IsInAbyss
                    if ${Return}
                    {
                        AM_UI.State:Set["ABYSS"]
                        break
                    }
                    if ${faultTries} > 5
                    {
                        AM_UI:Log["FAULT: could not dock after 5 attempts - stopping in space. CHECK THE CLIENT."]
                        AM_UI.Running:Set[FALSE]
                        break
                    }
                    call nav_DockHome
                    if ${Return}
                        AM_UI.State:Set["DOCKED"]
                    else
                        wait 300
                    break

                default
                    AM_UI.State:Set["FAULT"]
                    break
            }
            wait 5
        }

        AM_UI.State:Set["STOPPED"]
        AM_UI:Log["AbyssalMonkey stopped. Press Start to run again."]
        if ${AM_Config.Disable3D}
            AM_Ship:Set3D[TRUE]
        if ${AM_UI.QuitAfterStop}
            AM_UI.Quit:Set[TRUE]
    }

    AM_UI:Log["Exiting."]
    AM_UI:Shutdown
}
